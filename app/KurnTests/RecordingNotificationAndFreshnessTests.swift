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
        private var heldWaiter: CheckedContinuation<Void, Never>?
        private var holdAuthorizationStatus = false
        private var requestCount = 0
        private var posted: [Posted] = []
        private var removed: [String] = []
        private var active: Set<String> = []
        private var holdNextPost = false
        private var postGate: CheckedContinuation<Void, Never>?

        init(status: RecordingNotificationAuthorization = .authorized, grantOnRequest: Bool = true) {
            self.status = status
            self.grantOnRequest = grantOnRequest
        }

        func setStatus(_ new: RecordingNotificationAuthorization) { lock.withLock { status = new } }

        func holdNextStatusCheck() { lock.withLock { holdAuthorizationStatus = true } }

        /// Returns once a status check is parked on the hold.
        func waitUntilHeld() async {
            await withCheckedContinuation { continuation in
                let held = lock.withLock {
                    if authorizationGate != nil { return true }
                    heldWaiter = continuation
                    return false
                }
                if held { continuation.resume() }
            }
        }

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
                    let (alreadyReleased, waiter) = lock.withLock {
                        if holdAuthorizationStatus {
                            authorizationGate = continuation
                            defer { heldWaiter = nil }
                            return (false, heldWaiter)
                        }
                        return (true, nil)
                    }
                    waiter?.resume()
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

        func holdNextPostCall() { lock.withLock { holdNextPost = true } }
        var isPostHeld: Bool { lock.withLock { postGate != nil } }
        func releasePost() {
            let gate = lock.withLock { defer { postGate = nil }; return postGate }
            gate?.resume()
        }

        func post(identifier: String, body: String) async {
            let hold = lock.withLock { defer { holdNextPost = false }; return holdNextPost }
            if hold { await withCheckedContinuation { continuation in lock.withLock { postGate = continuation } } }
            lock.withLock {
                posted.append(Posted(identifier: identifier, body: body))
                active.insert(identifier)
            }
        }

        func remove(identifier: String) async {
            lock.withLock {
                removed.append(identifier)
                active.remove(identifier)
            }
        }

        var snapshotActive: Set<String> { lock.withLock { active } }

        var snapshotPosted: [Posted] { lock.withLock { posted } }
        var snapshotRemoved: [String] { lock.withLock { removed } }
        var snapshotRequests: Int { lock.withLock { requestCount } }
    }

    // MARK: - Interruption alert

    /// Drives one transition into an interruption and reports what each channel did.
    private func interrupt(
        _ coordinator: RecordingNotificationCoordinator,
        enabled: Bool = true,
        inBackground: Bool = true,
        alerts: @escaping @MainActor () -> Void
    ) async {
        await coordinator.interruptionBegan(isEnabledInSettings: enabled, isInBackground: inBackground, alertLiveActivity: alerts).value
    }

    @Test func settingOffSilencesBothChannels() async {
        for status in [RecordingNotificationAuthorization.authorized, .denied, .notDetermined] {
            let spy = SpyNotificationDelivery(status: status)
            let coordinator = RecordingNotificationCoordinator(delivery: spy)
            var alerts = 0
            await interrupt(coordinator, enabled: false) { alerts += 1 }
            #expect(alerts == 0 && spy.snapshotPosted.isEmpty, "\(status)")
        }
    }

    @Test func authorizedPostsOnlyTheLocalNotificationInBackgroundWithoutTheMeetingTitle() async {
        for inBackground in [true, false] {
            let spy = SpyNotificationDelivery(status: .authorized)
            let coordinator = RecordingNotificationCoordinator(delivery: spy)
            var alerts = 0
            await interrupt(coordinator, inBackground: inBackground) { alerts += 1 }
            #expect(alerts == 0)
            #expect(spy.snapshotPosted.map(\.identifier) == (inBackground ? [RecordingNotificationCoordinator.notificationIdentifier] : []))
            #expect(spy.snapshotPosted.allSatisfy { !$0.body.isEmpty })
        }
    }

    @Test func notAuthorizedFallsBackToTheLiveActivityOnlyInBackground() async {
        for status in [RecordingNotificationAuthorization.denied, .notDetermined] {
            for inBackground in [true, false] {
                let spy = SpyNotificationDelivery(status: status)
                let coordinator = RecordingNotificationCoordinator(delivery: spy)
                var alerts = 0
                await interrupt(coordinator, inBackground: inBackground) { alerts += 1 }
                #expect(alerts == (inBackground ? 1 : 0), "\(status) background=\(inBackground)")
                #expect(spy.snapshotPosted.isEmpty)
            }
        }
    }

    @Test func resumeRemovesTheNotification() async {
        let spy = SpyNotificationDelivery(status: .authorized)
        let coordinator = RecordingNotificationCoordinator(delivery: spy)
        await interrupt(coordinator) {}
        await coordinator.interruptionEnded().value
        #expect(spy.snapshotPosted.count == 1)
        #expect(spy.snapshotRemoved == [RecordingNotificationCoordinator.notificationIdentifier])
    }

    @Test func removeIssuedAfterAHeldPostStillLeavesNoNotification() async {
        let spy = SpyNotificationDelivery(status: .authorized)
        spy.holdNextPostCall()
        let coordinator = RecordingNotificationCoordinator(delivery: spy)
        let began = coordinator.interruptionBegan(isEnabledInSettings: true, isInBackground: true) {}
        for _ in 0..<100 where !spy.isPostHeld { await Task.yield() }
        #expect(spy.isPostHeld)
        let ended = coordinator.interruptionEnded()
        for _ in 0..<20 { await Task.yield() }
        spy.releasePost()
        await began.value
        await ended.value
        #expect(spy.snapshotPosted.count == 1)
        #expect(spy.snapshotActive.isEmpty)
    }

    @Test func twoRapidInterruptionsAlertTwiceEvenWhenTheFirstCheckIsStillPending() async {
        let spy = SpyNotificationDelivery(status: .denied)
        spy.holdNextStatusCheck()
        let coordinator = RecordingNotificationCoordinator(delivery: spy)
        var alerts = 0
        // The first interruption's authorization check is still pending when recording
        // resumes and a second interruption begins.
        let first = coordinator.interruptionBegan(isEnabledInSettings: true, isInBackground: true) { alerts += 1 }
        await spy.waitUntilHeld()
        let resumed = coordinator.interruptionEnded()
        let second = coordinator.interruptionBegan(isEnabledInSettings: true, isInBackground: true) { alerts += 1 }
        spy.releaseStatusCheck()
        await first.value
        await resumed.value
        await second.value
        #expect(alerts == 2)
    }

    @Test func authorizationChangingMidPauseDoesNotBlockTheNextInterruptionsAlert() async {
        let spy = SpyNotificationDelivery(status: .denied)
        let coordinator = RecordingNotificationCoordinator(delivery: spy)
        var alerts = 0
        await interrupt(coordinator) { alerts += 1 }
        spy.setStatus(.authorized)
        await coordinator.interruptionEnded().value
        await interrupt(coordinator) { alerts += 1 }
        #expect(alerts == 1 && spy.snapshotPosted.count == 1)

        spy.setStatus(.denied)
        await coordinator.interruptionEnded().value
        await interrupt(coordinator) { alerts += 1 }
        #expect(alerts == 2 && spy.snapshotPosted.count == 1)
    }

    @Test func noAlertWhenRecordingResumedWhileCheckingAuthorization() async {
        let spy = SpyNotificationDelivery(status: .authorized)
        spy.holdNextStatusCheck()
        let coordinator = RecordingNotificationCoordinator(delivery: spy)
        var alerts = 0
        let began = coordinator.interruptionBegan(isEnabledInSettings: true, isInBackground: true) { alerts += 1 }
        await spy.waitUntilHeld()
        let resumed = coordinator.interruptionEnded()
        spy.releaseStatusCheck()
        await began.value
        await resumed.value
        #expect(spy.snapshotPosted.isEmpty && alerts == 0)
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

        let removalsBeforeResume = spy.snapshotRemoved.count
        viewModel.togglePause()
        for _ in 0..<100 where spy.snapshotRemoved.count == removalsBeforeResume {
            await Task.yield()
        }
        #expect(spy.snapshotRemoved.count == removalsBeforeResume + 1)
        #expect(spy.snapshotRemoved.last == RecordingNotificationCoordinator.notificationIdentifier)
        #expect(!viewModel.hasInvoluntaryPause)
    }

    @Test func enteringBackgroundDuringAnInvoluntaryPauseRerunsTheInterruptionDecision() async throws {
        for authorized in [false, true] {
            let container = TestModelContainer.make()
            let context = container.mainContext
            let meeting = Meeting(title: "Synthetic")
            context.insert(meeting)
            try context.save()

            let spy = SpyNotificationDelivery(status: authorized ? .authorized : .denied)
            let recorder = AudioRecorderService(
                engine: FakeAudioCaptureEngine(),
                sink: FakeAudioSinkWriting(),
                stallInterval: 3_600,
                microphonePermission: { true }
            )
            var inBackground = false
            var alerts = 0
            let viewModel = RecorderViewModel(
                meeting: meeting,
                modelContext: context,
                defaultMode: .onDevice,
                options: RecorderOptions(alwaysUseBuiltInMic: true, notifyOnRecordingInterruption: true),
                recorder: recorder,
                fileFinalizer: StubRecordingFileFinalizer(result: FinalizedRecordingFile(duration: 4, fileSize: 2_048)),
                lifecycleSaver: ScriptedRecordingLifecycleSaver(),
                notificationCoordinator: RecordingNotificationCoordinator(delivery: spy),
                isInBackground: { inBackground },
                alertLiveActivity: { alerts += 1 }
            )
            defer { viewModel.cancel() }
            await viewModel.startRecording()

            recorder.handleCaptureEvent(.interruptionBegan)
            for _ in 0..<100 { await Task.yield() }
            // Foreground: the in-app banner covers it, nothing alerts.
            #expect(spy.snapshotPosted.isEmpty && alerts == 0, "authorized=\(authorized)")

            inBackground = true
            viewModel.handleSceneDidEnterBackground()
            for _ in 0..<100 { await Task.yield() }
            // Authorized: notification posted now. Denied: Live Activity alert path ran.
            #expect(spy.snapshotPosted.count == (authorized ? 1 : 0) && alerts == (authorized ? 0 : 1), "authorized=\(authorized)")
            #expect(Set(spy.snapshotPosted.map(\.identifier)).count <= 1)
        }
    }

    @Test func viewModelNotifiesWhenResumingAUserPauseFails() async throws {
        let container = TestModelContainer.make()
        let context = container.mainContext
        let meeting = Meeting(title: "Synthetic")
        context.insert(meeting)
        try context.save()

        let spy = SpyNotificationDelivery(status: .authorized)
        let coordinator = RecordingNotificationCoordinator(delivery: spy)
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
            isInBackground: { true }
        )
        defer { viewModel.cancel() }

        await viewModel.startRecording()
        viewModel.togglePause()
        #expect(viewModel.state == .paused)
        #expect(spy.snapshotPosted.isEmpty, "the user's own pause stays quiet")

        engine.stopBehindTheRecordersBack()
        engine.failNextStarts(1)
        viewModel.togglePause()
        for _ in 0..<100 where spy.snapshotPosted.isEmpty {
            await Task.yield()
        }
        #expect(viewModel.lastResumeOutcome == .failed)
        #expect(spy.snapshotPosted.count == 1)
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
