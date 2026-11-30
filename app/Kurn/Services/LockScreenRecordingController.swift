//
//  LockScreenRecordingController.swift
//  Kurn
//
//  Owns the ActivityKit lifecycle for an active recording. The Widget Extension
//  renders the Lock Screen / Dynamic Island UI; the app keeps this activity in
//  sync with the recorder state and renews `staleDate` as written frames advance.
//

import ActivityKit
import Foundation

/// Last-writer-wins ordering for Live Activity updates: each state change takes a
/// ticket, and an update whose ticket is older than one already applied is dropped.
struct ActivityUpdateSequence {
    private var issued = 0
    private var applied = 0

    mutating func issue() -> Int {
        issued += 1
        return issued
    }

    mutating func shouldApply(_ ticket: Int) -> Bool {
        guard ticket > applied else { return false }
        applied = ticket
        return true
    }
}

@MainActor
final class LockScreenRecordingController {
    // H8 PR 18: `Activity<T>.update`/`end` are `nonisolated` async methods in
    // ActivityKit, so passing a `@MainActor`-isolated property triggers Swift 6's
    // region check even though every call site is serialized on `@MainActor`.
    private nonisolated(unsafe) var activity: Activity<RecordingActivityAttributes>?

    private var title = ""
    private var state: AudioRecorderService.State = .idle
    private var elapsed: TimeInterval = 0
    private var highlightCount = 0
    private var currentStaleDate: Date?
    private var isActive = false
    // H8 PR 19: `runID` + `startTask` keep an `end()` that runs before the
    // unstructured `start()` task from leaving an orphaned Live Activity behind.
    private var runID = UUID()
    private var startTask: Task<Void, Never>?
    private var updateSequence = ActivityUpdateSequence()
    typealias UpdateSink = @MainActor (ActivityContent<RecordingActivityAttributes.ContentState>) async -> Void
    /// Test seam; `nil` writes to the real activity. Ordering itself comes from
    /// `ActivityUpdateChain.shared`, which the Live Activity's intent also uses.
    private let applyUpdate: UpdateSink?

    init(applyUpdate: UpdateSink? = nil) {
        self.applyUpdate = applyUpdate
    }

    func start(
        title: String,
        state: AudioRecorderService.State,
        elapsed: TimeInterval,
        highlightCount: Int
    ) {
        self.title = title
        self.state = state
        self.elapsed = elapsed
        self.highlightCount = highlightCount
        let staleDate = RecordingSurfacePayloads.activityStaleDate(for: state)
        self.currentStaleDate = staleDate
        self.isActive = true
        let id = UUID()
        runID = id

        let activitiesEnabled = ActivityAuthorizationInfo().areActivitiesEnabled
        AppLog.recorderUI.atNotice.notice("LockScreenRecordingController: start requested, activitiesEnabled=\(activitiesEnabled, privacy: .public)")
        guard activitiesEnabled else { return }

        startTask = Task { [weak self] in
            guard let self else { return }
            guard self.runID == id else {
                AppLog.recorderUI.atNotice.notice("LockScreenRecordingController: start superseded before running, skipped")
                return
            }
            do {
                let attributes = RecordingActivityAttributes(meetingTitle: title)
                let content = ActivityContent(
                    state: self.contentState(state: state, elapsed: elapsed, highlightCount: highlightCount),
                    staleDate: staleDate
                )
                self.activity = try Activity.request(
                    attributes: attributes,
                    content: content,
                    pushType: nil
                )
                AppLog.recorderUI.atNotice.notice("LockScreenRecordingController: Live Activity started")
            } catch {
                AppLog.recorderUI.atError.error("LockScreenRecordingController: Activity.request failed code=\(error.publicLogCode, privacy: .public) detail=\(error.localizedDescription, privacy: .private)")
                self.activity = nil
            }
        }
    }

    func update(
        state: AudioRecorderService.State,
        elapsed: TimeInterval,
        highlightCount: Int,
        pauseReason: AudioRecorderPauseReason? = nil,
        isInBackground: Bool = false,
        notificationWillDeliver: Bool = true
    ) {
        guard isActive else { return }
        let staleDate = RecordingSurfacePayloads.activityStaleDate(for: state)
        let alert = Self.shouldAlert(
            state: state,
            pauseReason: pauseReason,
            isInBackground: isInBackground,
            notificationWillDeliver: notificationWillDeliver
        ) ? Self.interruptionAlert : nil
        pushUpdate(state: state, elapsed: elapsed, highlightCount: highlightCount, staleDate: staleDate, alert: alert)
    }

    /// An involuntary pause re-presents the activity as a banner on devices
    /// without a Dynamic Island (iPad), where it is otherwise only on the Lock
    /// Screen; the user's own pause stays quiet. It alerts only as the fallback
    /// for the local interruption notification (never both sounds) and never
    /// while the app is on screen.
    nonisolated static func shouldAlert(
        state: AudioRecorderService.State,
        pauseReason: AudioRecorderPauseReason?,
        isInBackground: Bool,
        notificationWillDeliver: Bool
    ) -> Bool {
        state == .paused && pauseReason?.isInvoluntary == true && isInBackground && !notificationWillDeliver
    }

    // No meeting title: the banner can show on a locked or shared screen.
    // ActivityKit has no silent `AlertSound`, so this uses the default one.
    private static let interruptionAlert = AlertConfiguration(
        title: "recorder.live_activity.alert.title",
        body: "recorder.live_activity.alert.body",
        sound: .default
    )

    /// Updates highlight metadata without extending the existing freshness deadline.
    func updateHighlightCount(state: AudioRecorderService.State, elapsed: TimeInterval, highlightCount: Int) {
        guard isActive else { return }
        let staleDate = state == .recording ? currentStaleDate : nil
        pushUpdate(state: state, elapsed: elapsed, highlightCount: highlightCount, staleDate: staleDate)
    }

    /// Extends `staleDate` only when the recorder's watchdog confirms written
    /// output frames have advanced.
    func renewFreshness(elapsed: TimeInterval, highlightCount: Int, staleDate: Date) {
        guard isActive, state == .recording else { return }
        pushUpdate(state: .recording, elapsed: elapsed, highlightCount: highlightCount, staleDate: staleDate)
    }

    func end() {
        guard isActive else { return }

        AppLog.recorderUI.atNotice.notice("LockScreenRecordingController: end")

        let finalContent = ActivityContent(
            state: contentState(state: .idle, elapsed: elapsed, highlightCount: highlightCount),
            staleDate: nil
        )

        title = ""
        state = .idle
        elapsed = 0
        highlightCount = 0
        currentStaleDate = nil
        isActive = false
        runID = UUID()
        startTask?.cancel()
        startTask = nil

        // Queued behind pending updates so none lands after the end.
        // Strong self on purpose: the recorder session can be released right after a stop.
        // The activity is taken now so a start() before this runs can't have its new one ended.
        let endingID = activity?.id
        activity = nil
        ActivityUpdateChain.shared.enqueue {
            await Self.endActivity(id: endingID, finalContent)
        }
    }

    private nonisolated static func endActivity(
        id: String?, _ content: ActivityContent<RecordingActivityAttributes.ContentState>
    ) async {
        await Activity<RecordingActivityAttributes>.activities.first { $0.id == id }?
            .end(content, dismissalPolicy: .immediate)
    }

    func pushUpdate(
        state: AudioRecorderService.State,
        elapsed: TimeInterval,
        highlightCount: Int,
        staleDate: Date?,
        alert: AlertConfiguration? = nil
    ) {
        self.state = state
        self.elapsed = elapsed
        self.highlightCount = highlightCount
        self.currentStaleDate = staleDate

        AppLog.recorderUI.atDebug.debug("LockScreenRecordingController: update state=\(String(describing: state), privacy: .public)")

        let content = ActivityContent(
            state: contentState(state: state, elapsed: elapsed, highlightCount: highlightCount),
            staleDate: staleDate
        )
        let id = runID
        let ticket = updateSequence.issue()

        ActivityUpdateChain.shared.enqueue { [weak self] in
            guard let self, self.runID == id, self.updateSequence.shouldApply(ticket) else { return }
            if let sink = self.applyUpdate {
                await sink(content)
            } else {
                await self.activity?.update(content, alertConfiguration: alert)
            }
        }
    }

    private func contentState(
        state: AudioRecorderService.State,
        elapsed: TimeInterval,
        highlightCount: Int
    ) -> RecordingActivityAttributes.ContentState {
        RecordingSurfacePayloads.activityState(for: state, elapsed: elapsed, highlightCount: highlightCount)
    }
}
