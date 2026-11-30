//
//  RecordingNotificationAndFreshnessTests.swift
//  KurnTests
//
//  Unit tests for background interruption notification decisions, Live Activity
//  freshness renewal, and RecordingCommandRouter intent outcome reporting.
//

import Foundation
import KurnCore
import SwiftData
import Testing
@testable import Kurn

@MainActor
@Suite("Recording notification and Live Activity freshness")
struct RecordingNotificationAndFreshnessTests {

    private final class MutableClock: @unchecked Sendable {
        private let lock = NSLock()
        private var monotonic: TimeInterval
        private var wall: Date

        init(monotonic: TimeInterval = 10, wall: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
            self.monotonic = monotonic
            self.wall = wall
        }

        func nowMonotonic() -> TimeInterval { lock.withLock { monotonic } }
        func nowWall() -> Date { lock.withLock { wall } }

        func advance(by seconds: TimeInterval) {
            lock.withLock {
                monotonic += seconds
                wall = wall.addingTimeInterval(seconds)
            }
        }
    }

    private final class SpyNotificationDelivery: RecordingNotificationDelivering, @unchecked Sendable {
        struct Posted: Equatable, Sendable {
            let identifier: String
            let body: String
        }

        private let lock = NSLock()
        private var status: RecordingNotificationAuthorization
        private var grantOnRequest: Bool
        private var authorizationGate: CheckedContinuation<Void, Never>?
        private var holdAuthorizationStatus = false
        private var requestCount = 0
        private var posted: [Posted] = []
        private var removed: [String] = []

        init(status: RecordingNotificationAuthorization = .authorized, grantOnRequest: Bool = true) {
            self.status = status
            self.grantOnRequest = grantOnRequest
        }

        func setStatus(_ new: RecordingNotificationAuthorization) { lock.withLock { status = new } }

        func holdNextStatusCheck() { lock.withLock { holdAuthorizationStatus = true } }

        func releaseStatusCheck() {
            let gate = lock.withLock {
                holdAuthorizationStatus = false
                defer { authorizationGate = nil }
                return authorizationGate
            }
            gate?.resume()
        }

        func authorizationStatus() async -> RecordingNotificationAuthorization {
            let shouldHold = lock.withLock { holdAuthorizationStatus }
            if shouldHold {
                await withCheckedContinuation { continuation in
                    let alreadyReleased = lock.withLock {
                        if holdAuthorizationStatus {
                            authorizationGate = continuation
                            return false
                        }
                        return true
                    }
                    if alreadyReleased { continuation.resume() }
                }
            }
            return lock.withLock { status }
        }

        func requestAuthorization() async -> Bool {
            lock.withLock {
                requestCount += 1
                if grantOnRequest { status = .authorized }
                return grantOnRequest
            }
        }

        func post(identifier: String, body: String) async {
            lock.withLock { posted.append(Posted(identifier: identifier, body: body)) }
        }

        func remove(identifier: String) async {
            lock.withLock { removed.append(identifier) }
        }

        var snapshotPosted: [Posted] { lock.withLock { posted } }
        var snapshotRemoved: [String] { lock.withLock { removed } }
        var snapshotRequests: Int { lock.withLock { requestCount } }
    }

    // MARK: - Notification policy

    @Test func notificationPolicyPostsOnceForInvoluntaryBackgroundPauseAndRemovesOnResumeOrStop() {
        var policy = RecordingNotificationPolicy()

        #expect(policy.evaluate(
            .init(state: .paused, pauseReason: .userToggle, lastResumeOutcome: nil, isInBackground: true, isEnabledInSettings: true),
            authorization: .authorized
        ) == .none)

        #expect(policy.evaluate(
            .init(state: .paused, pauseReason: .audioInterruption, lastResumeOutcome: nil, isInBackground: false, isEnabledInSettings: true),
            authorization: .authorized
        ) == .none)

        #expect(policy.evaluate(
            .init(state: .paused, pauseReason: .audioInterruption, lastResumeOutcome: nil, isInBackground: true, isEnabledInSettings: false),
            authorization: .authorized
        ) == .none)

        #expect(policy.evaluate(
            .init(state: .paused, pauseReason: .audioInterruption, lastResumeOutcome: nil, isInBackground: true, isEnabledInSettings: true),
            authorization: .denied
        ) == .none)

        #expect(policy.evaluate(
            .init(state: .paused, pauseReason: .audioInterruption, lastResumeOutcome: nil, isInBackground: true, isEnabledInSettings: true),
            authorization: .notDetermined
        ) == .none)

        let posted = policy.evaluate(
            .init(state: .paused, pauseReason: .audioInterruption, lastResumeOutcome: nil, isInBackground: true, isEnabledInSettings: true),
            authorization: .authorized
        )
        guard case .post(let content) = posted else {
            Issue.record("expected notification to be posted")
            return
        }
        #expect(content.identifier == RecordingNotificationPolicy.notificationIdentifier)
        #expect(!content.body.isEmpty)

        // Repeated evaluation while still paused does not duplicate.
        #expect(policy.evaluate(
            .init(state: .paused, pauseReason: .audioInterruption, lastResumeOutcome: .autoResumeFailed, isInBackground: true, isEnabledInSettings: true),
            authorization: .authorized
        ) == .none)

        // Resuming removes the notification.
        #expect(policy.evaluate(
            .init(state: .recording, pauseReason: nil, lastResumeOutcome: .autoResumed, isInBackground: true, isEnabledInSettings: true),
            authorization: .authorized
        ) == .remove)

        // Route lost posts again; stopping removes it.
        guard case .post = policy.evaluate(
            .init(state: .paused, pauseReason: .routeChanged, lastResumeOutcome: nil, isInBackground: true, isEnabledInSettings: true),
            authorization: .authorized
        ) else {
            Issue.record("expected route-lost notification")
            return
        }
        #expect(policy.evaluate(
            .init(state: .idle, pauseReason: nil, lastResumeOutcome: nil, isInBackground: true, isEnabledInSettings: true),
            authorization: .authorized
        ) == .remove)
    }

    @Test(arguments: [
        AudioRecorderPauseReason.audioInterruption,
        .routeChanged,
        .captureStalled,
        .sinkFailure,
        .engineRecoveryFailed,
        .engineRestartFailed
    ])
    func everyInvoluntaryPauseReasonNotifiesInBackground(reason: AudioRecorderPauseReason) {
        var policy = RecordingNotificationPolicy()
        let action = policy.evaluate(
            .init(state: .paused, pauseReason: reason, lastResumeOutcome: nil, isInBackground: true, isEnabledInSettings: true),
            authorization: .authorized
        )
        guard case .post = action else {
            Issue.record("expected notification for \(reason.rawValue)")
            return
        }
    }

    // One decision picks exactly one channel: the local notification, or the Live Activity banner.
    private func liveActivityAlerts(
        status: RecordingNotificationAuthorization,
        enabled: Bool = true,
        inBackground: Bool = true,
        state: AudioRecorderState = .paused,
        reason: AudioRecorderPauseReason? = .audioInterruption
    ) async -> (alerts: Int, posts: Int) {
        let spy = SpyNotificationDelivery(status: status)
        let coordinator = RecordingNotificationCoordinator(delivery: spy)
        var alerts = 0
        await coordinator.syncNow(
            .init(state: state, pauseReason: reason, lastResumeOutcome: nil, isInBackground: inBackground, isEnabledInSettings: enabled),
            alertLiveActivity: { alerts += 1 }
        )
        return (alerts, spy.snapshotPosted.count)
    }

    @Test func interruptionSettingOffSilencesBothChannels() async {
        for status in [RecordingNotificationAuthorization.authorized, .denied, .notDetermined] {
            let r = await liveActivityAlerts(status: status, enabled: false)
            #expect(r.alerts == 0 && r.posts == 0, "\(status)")
        }
    }

    @Test func authorizedUsesOnlyTheLocalNotification() async {
        let r = await liveActivityAlerts(status: .authorized)
        #expect(r.alerts == 0 && r.posts == 1)
    }

    @Test func notAuthorizedFallsBackToOnlyTheLiveActivityAlert() async {
        for status in [RecordingNotificationAuthorization.denied, .notDetermined] {
            let r = await liveActivityAlerts(status: status)
            #expect(r.alerts == 1 && r.posts == 0, "\(status)")
        }
    }

    @Test func foregroundAndVoluntaryPausesNeverAlert() async {
        for status in [RecordingNotificationAuthorization.authorized, .denied] {
            let fg = await liveActivityAlerts(status: status, inBackground: false)
            #expect(fg.alerts == 0 && fg.posts == 0)
            let user = await liveActivityAlerts(status: status, reason: .userToggle)
            #expect(user.alerts == 0 && user.posts == 0)
            let rec = await liveActivityAlerts(status: status, state: .recording, reason: nil)
            #expect(rec.alerts == 0 && rec.posts == 0)
        }
    }

    private static let pausedInBackground = RecordingNotificationSnapshot(
        state: .paused, pauseReason: .audioInterruption, lastResumeOutcome: nil, isInBackground: true, isEnabledInSettings: true
    )

    @Test func rapidSecondInterruptionStillAlertsWhenResumeSnapshotWasSuperseded() async {
        let spy = SpyNotificationDelivery(status: .denied)
        let coordinator = RecordingNotificationCoordinator(delivery: spy)
        var alerts = 0
        let alert: @MainActor () -> Void = { alerts += 1 }
        let paused = Self.pausedInBackground
        var recording = paused
        recording.state = .recording
        recording.pauseReason = nil

        await coordinator.syncNow(paused, alertLiveActivity: alert)
        #expect(alerts == 1)

        // Resume and the next interruption land before the resume task ever runs.
        coordinator.sync(recording, alertLiveActivity: alert)
        coordinator.sync(paused, alertLiveActivity: alert)
        for _ in 0..<50 { await Task.yield() }

        #expect(alerts == 2)
    }

    @Test func authorizationChangingMidPauseNeverAlertsOnBothChannels() async {
        let spy = SpyNotificationDelivery(status: .denied)
        let coordinator = RecordingNotificationCoordinator(delivery: spy)
        var alerts = 0
        let alert: @MainActor () -> Void = { alerts += 1 }

        await coordinator.syncNow(Self.pausedInBackground, alertLiveActivity: alert)
        spy.setStatus(.authorized)
        await coordinator.syncNow(Self.pausedInBackground, alertLiveActivity: alert)
        #expect(alerts == 1 && spy.snapshotPosted.isEmpty)

        // Next interruption: posted by notification, then authorization revoked mid-pause.
        var recording = Self.pausedInBackground
        recording.state = .recording
        recording.pauseReason = nil
        await coordinator.syncNow(recording, alertLiveActivity: alert)
        await coordinator.syncNow(Self.pausedInBackground, alertLiveActivity: alert)
        spy.setStatus(.denied)
        await coordinator.syncNow(Self.pausedInBackground, alertLiveActivity: alert)
        #expect(spy.snapshotPosted.count == 1 && alerts == 1)
    }

    @Test func liveActivityAlertFiresOncePerInterruption() {
        var policy = RecordingNotificationPolicy()
        let paused = RecordingNotificationSnapshot(
            state: .paused, pauseReason: .audioInterruption, lastResumeOutcome: nil, isInBackground: true, isEnabledInSettings: true
        )
        let first = policy.shouldAlertLiveActivity(paused, authorization: .denied)
        let repeated = policy.shouldAlertLiveActivity(paused, authorization: .denied)
        var recording = paused
        recording.state = .recording
        let whileRecording = policy.shouldAlertLiveActivity(recording, authorization: .denied)
        let next = policy.shouldAlertLiveActivity(paused, authorization: .denied)
        #expect(first && !repeated && !whileRecording && next)
    }

    @Test func failedResumeAfterUserPauseNotifiesInBackgroundAndReturningToForegroundRemovesIt() {
        var policy = RecordingNotificationPolicy()
        guard case .post = policy.evaluate(
            .init(state: .paused, pauseReason: .userToggle, lastResumeOutcome: .failed, isInBackground: true, isEnabledInSettings: true),
            authorization: .authorized
        ) else {
            Issue.record("expected notification when resume fails in background")
            return
        }

        let onForeground = policy.evaluate(
            .init(state: .paused, pauseReason: .userToggle, lastResumeOutcome: .failed, isInBackground: false, isEnabledInSettings: true),
            authorization: .authorized
        )
        #expect(onForeground == .remove)
    }

    @Test func coordinatorDropsStaleBackgroundNotificationIfRecordingResumedWhileCheckingAuth() async {
        let spy = SpyNotificationDelivery(status: .authorized)
        spy.holdNextStatusCheck()
        let coordinator = RecordingNotificationCoordinator(delivery: spy)

        coordinator.sync(.init(
            state: .paused,
            pauseReason: .audioInterruption,
            lastResumeOutcome: nil,
            isInBackground: true,
            isEnabledInSettings: true
        ))
        await Task.yield()

        await coordinator.syncNow(.init(
            state: .recording,
            pauseReason: nil,
            lastResumeOutcome: .autoResumed,
            isInBackground: true,
            isEnabledInSettings: true
        ))
        spy.releaseStatusCheck()
        for _ in 0..<20 { await Task.yield() }

        #expect(spy.snapshotPosted.isEmpty)
    }

    @Test func viewModelRequestsNotificationPermissionAfterCaptureStartsAndNotifiesWithoutMeetingTitle() async throws {
        let container = TestModelContainer.make()
        let context = container.mainContext
        let meeting = Meeting(title: "Confidential Launch Review")
        context.insert(meeting)
        try context.save()

        let spy = SpyNotificationDelivery(status: .notDetermined, grantOnRequest: true)
        let coordinator = RecordingNotificationCoordinator(delivery: spy)
        var inBackground = false
        let engine = FakeAudioCaptureEngine()
        let recorder = AudioRecorderService(
            engine: engine,
            sink: FakeAudioSinkWriting(),
            stallInterval: 3_600,
            microphonePermission: { true }
        )
        let viewModel = RecorderViewModel(
            meeting: meeting,
            modelContext: context,
            defaultMode: .onDevice,
            options: RecorderOptions(alwaysUseBuiltInMic: true, notifyOnRecordingInterruption: true),
            recorder: recorder,
            fileFinalizer: StubRecordingFileFinalizer(result: FinalizedRecordingFile(duration: 4, fileSize: 2_048)),
            lifecycleSaver: ScriptedRecordingLifecycleSaver(),
            notificationCoordinator: coordinator,
            isInBackground: { inBackground }
        )
        defer { viewModel.cancel() }

        await viewModel.startRecording()
        for _ in 0..<100 where spy.snapshotRequests == 0 {
            await Task.yield()
        }
        #expect(viewModel.state == .recording)
        #expect(spy.snapshotRequests == 1)

        inBackground = true
        recorder.handleCaptureEvent(.interruptionBegan)
        for _ in 0..<100 where spy.snapshotPosted.isEmpty {
            await Task.yield()
        }
        #expect(spy.snapshotPosted.count == 1)
        #expect(!spy.snapshotPosted[0].body.contains("Confidential"))
        #expect(viewModel.pauseReason == .audioInterruption)
        #expect(viewModel.hasInvoluntaryPause)

        viewModel.togglePause()
        for _ in 0..<100 where spy.snapshotRemoved.isEmpty {
            await Task.yield()
        }
        #expect(spy.snapshotRemoved == [RecordingNotificationPolicy.notificationIdentifier])
        #expect(!viewModel.hasInvoluntaryPause)
    }

    // MARK: - Live Activity freshness renewal & intent routing

    @Test func freshnessTrackerRenewsOnlyWhenFramesAdvanceAndIntervalElapsed() {
        let wall0 = Date(timeIntervalSince1970: 1_700_000_000)
        var tracker = LiveActivityFreshnessTracker(renewalInterval: 30, staleInterval: 90)
        tracker.reset(writtenFrames: 0, now: 100)

        #expect(tracker.nextStaleDate(writtenFrames: 1024, monotonicNow: 129.9, wallNow: wall0.addingTimeInterval(29.9)) == nil)
        #expect(tracker.nextStaleDate(writtenFrames: 0, monotonicNow: 130, wallNow: wall0.addingTimeInterval(30)) == nil)

        let wall30 = wall0.addingTimeInterval(30)
        #expect(tracker.nextStaleDate(writtenFrames: 4096, monotonicNow: 130, wallNow: wall30) == wall30.addingTimeInterval(90))
        #expect(tracker.nextStaleDate(writtenFrames: 8192, monotonicNow: 145, wallNow: wall0.addingTimeInterval(45)) == nil)
        #expect(tracker.nextStaleDate(writtenFrames: 4096, monotonicNow: 160, wallNow: wall0.addingTimeInterval(60)) == nil)

        let wall60 = wall0.addingTimeInterval(60)
        #expect(tracker.nextStaleDate(writtenFrames: 12_288, monotonicNow: 160, wallNow: wall60) == wall60.addingTimeInterval(90))
    }

    @Test func recorderWatchdogRenewsFreshnessOnConfirmedFrameProgressAndSkipsStalls() async throws {
        let clock = MutableClock()
        let engine = FakeAudioCaptureEngine()
        let recorder = AudioRecorderService(
            engine: engine,
            sink: FakeAudioSinkWriting(),
            stallInterval: 5,
            monotonicNow: { clock.nowMonotonic() },
            wallNow: { clock.nowWall() }
        )
        let fileName = "bg-freshness-\(UUID().uuidString).m4a"
        defer {
            recorder.cancel()
            AudioFileStore.delete(fileName: fileName)
        }

        var renewedDates: [Date] = []
        recorder.onFreshnessRenewed = { renewedDates.append($0) }

        try await recorder.start(fileName: fileName)

        clock.advance(by: 2)
        #expect(!recorder.pollCaptureProgress(snapshot: AudioSinkSnapshot(writtenOutputFrames: 1000), now: clock.nowMonotonic()))
        #expect(renewedDates.isEmpty)

        for step in 1...15 {
            clock.advance(by: 2)
            #expect(!recorder.pollCaptureProgress(
                snapshot: AudioSinkSnapshot(writtenOutputFrames: Int64(1000 + step * 1000)),
                now: clock.nowMonotonic()
            ))
        }
        #expect(renewedDates.count == 1)

        clock.advance(by: 6)
        #expect(recorder.pollCaptureProgress(
            snapshot: AudioSinkSnapshot(writtenOutputFrames: 16_000),
            now: clock.nowMonotonic()
        ))
        #expect(recorder.state == .paused)
        #expect(recorder.pauseReason == .captureStalled)
        #expect(renewedDates.count == 1)
    }

    @Test func liveActivityStaleDateIsSetOnlyWhileRecording() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(RecordingSurfacePayloads.activityStaleDate(for: .recording, now: now) == now.addingTimeInterval(90))
        #expect(RecordingSurfacePayloads.activityStaleDate(for: .paused, now: now) == nil)
        #expect(RecordingSurfacePayloads.activityStaleDate(for: .idle, now: now) == nil)
    }

    @Test func commandRouterIntentOutcomeReflectsActualRecorderStateWhenResumeFails() {
        let router = RecordingCommandRouter.shared
        defer { router.unregister() }

        var isPaused = true
        let resumeSucceeds = false
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        router.register(
            onTogglePause: { if resumeSucceeds { isPaused.toggle() } },
            onPause: { isPaused = true },
            onResume: { if resumeSucceeds { isPaused = false } },
            onStop: { true },
            onHighlight: {},
            activityState: {
                RecordingActivityAttributes.ContentState(
                    isPaused: isPaused,
                    elapsed: 42,
                    referenceDate: now,
                    highlightCount: 0
                )
            }
        )

        let outcome = router.handleForIntent(.togglePause)
        #expect(outcome.handled)
        #expect(outcome.activityState?.isPaused == true)
        #expect(RecordingActivityAttributes.staleDate(isPaused: outcome.activityState?.isPaused ?? true, from: now) == nil)
    }
}
