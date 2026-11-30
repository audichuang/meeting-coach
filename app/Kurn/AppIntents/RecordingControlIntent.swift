//
//  RecordingControlIntent.swift
//  Kurn
//
//  The Live Activity's pause/resume, stop and highlight buttons. Compiled into
//  both the Kurn and KurnLiveActivityExtension targets, like
//  `StartRecordingIntent`, so the widget can reference it in `Button(intent:)`.
//
//  These buttons used to be `Link`s to `kurn://recording/...`. A custom URL
//  scheme is public: any app can open it, and any web page can after Safari's
//  confirmation, so anything on the device could stop or pause a meeting
//  being recorded. An App Intent is reachable only from the surfaces the
//  system wires it to (here, the Live Activity), and `isDiscoverable = false`
//  keeps it out of Shortcuts and Spotlight.
//
//  A `LiveActivityIntent` that is a member of the app target runs in the app's
//  process, so `perform()` reaches the live recorder through
//  `RecordingControlRouting.handler`, which `KurnApp` installs at launch. The
//  hook exists for the same reason `StartRecordingIntent` posts a
//  notification: the extension target cannot name `RecordingCommandRouter`.
//
//  Stop and pause also update the Live Activity here, before `perform()`
//  returns. The recorder's own `LockScreenRecordingController` calls run in
//  unstructured tasks, and once capture stops or pauses nothing may keep a
//  backgrounded app running: iOS can suspend it as soon as the intent returns,
//  before those tasks run, leaving the activity on the Lock Screen with its
//  timer still counting over a recording that has stopped or paused.
//

import ActivityKit
import AppIntents
import Foundation

/// What a Live Activity button asks the recorder to do.
enum RecordingControlAction: String, Sendable, CaseIterable {
    case togglePause
    case stop
    case highlight
}

/// Post-action result handed back from the live recorder to `RecordingControlIntent`.
/// Carrying the actual `ContentState` avoids guessing a toggle when resume fails
/// and preserves a valid `staleDate` while recording.
struct RecordingControlOutcome: Equatable, Sendable {
    let handled: Bool
    let activityState: RecordingActivityAttributes.ContentState?
}

/// The app-side receiver for `RecordingControlIntent`. `nil` in the widget
/// extension's process, where there is no recorder to reach.
enum RecordingControlRouting {
    @MainActor static var handler: ((RecordingControlAction) -> RecordingControlOutcome)?
}

struct RecordingControlIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "intent.recordingControl.title"
    static let isDiscoverable = false

    @Parameter(title: "intent.recordingControl.action")
    var actionRawValue: String

    init() {
        actionRawValue = RecordingControlAction.togglePause.rawValue
    }

    init(_ action: RecordingControlAction) {
        actionRawValue = action.rawValue
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        guard let action = RecordingControlAction(rawValue: actionRawValue) else { return .result() }
        let outcome = RecordingControlRouting.handler?(action)
            ?? RecordingControlOutcome(handled: false, activityState: nil)
        // Through the same chain as the recorder's own controller, so this write
        // cannot be overtaken by (or overtake) one it queued, and perform() still
        // returns only after the write was issued. The target activities are taken
        // before queueing: a recording started while this waits must not be touched.
        let targets = Activity<RecordingActivityAttributes>.activities.map(\.id)
        switch action {
        case .stop:
            await ActivityUpdateChain.shared.run(on: targets) { await Self.endRecordingActivities($0) }
        case .togglePause:
            if outcome.handled, let state = outcome.activityState {
                await ActivityUpdateChain.shared.run(on: targets) { await Self.updateRecordingActivities($0, to: state) }
            }
        case .highlight:
            break
        }
        return .result()
    }

    private nonisolated static func updateRecordingActivities(
        _ ids: [String],
        to state: RecordingActivityAttributes.ContentState
    ) async {
        let staleDate = RecordingActivityAttributes.staleDate(
            isPaused: state.isPaused,
            from: state.referenceDate
        )
        let content = ActivityContent(state: state, staleDate: staleDate)
        for activity in Activity<RecordingActivityAttributes>.activities where ids.contains(activity.id) {
            await activity.update(content)
        }
    }

    /// Ends every recording Live Activity and waits for it, so the activity is
    /// gone before the system may suspend the app. After a stop none of them
    /// has a live recorder behind it, including one a killed process left.
    private nonisolated static func endRecordingActivities(_ ids: [String]) async {
        for activity in Activity<RecordingActivityAttributes>.activities where ids.contains(activity.id) {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }
}
