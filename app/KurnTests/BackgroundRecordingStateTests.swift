//
//  BackgroundRecordingStateTests.swift
//  KurnTests
//
//  Unit tests for typed recorder pause reasons and resume outcomes, foreground
//  pause banner presentation, minimized session surfacing, and settings default.
//

import AVFoundation
import Foundation
import KurnCore
import SwiftData
import Testing
@testable import Kurn

@MainActor
@Suite("Background recording state")
struct BackgroundRecordingStateTests {

    private final class MutableClock: @unchecked Sendable {
        private let lock = NSLock()
        private var monotonic: TimeInterval
        private var wall: Date

        init(monotonic: TimeInterval = 100, wall: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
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

    // MARK: - Recorder pause reasons & resume outcomes

    @Test func interruptionTransitionsExposeTypedPauseReasonTimestampAndResumeOutcomes() async throws {
        let clock = MutableClock()
        let engine = FakeAudioCaptureEngine()
        let sink = FakeAudioSinkWriting()
        let recorder = AudioRecorderService(
            engine: engine,
            sink: sink,
            stallInterval: 3_600,
            monotonicNow: { clock.nowMonotonic() },
            wallNow: { clock.nowWall() },
            microphonePermission: { true }
        )
        let fileName = "bg-state-\(UUID().uuidString).m4a"
        defer {
            recorder.cancel()
            AudioFileStore.delete(fileName: fileName)
        }

        var outcomes: [AudioRecorderResumeOutcome] = []
        recorder.onResumeAttempted = { outcomes.append($0) }

        try await recorder.start(fileName: fileName)
        #expect(recorder.pauseReason == nil)
        #expect(recorder.pausedAt == nil)
        #expect(recorder.lastResumeOutcome == nil)

        // Interruption pauses with `.audioInterruption` and honest timestamp.
        let interruptionTime = clock.nowWall()
        recorder.handleCaptureEvent(.interruptionBegan)
        #expect(recorder.state == .paused)
        #expect(recorder.pauseReason == .audioInterruption)
        #expect(recorder.pausedAt == interruptionTime)
        #expect(recorder.lastResumeOutcome == nil)

        // Interruption ends with auto-resume requested, but engine.start() fails.
        engine.stopBehindTheRecordersBack()
        engine.failNextStarts(1)
        recorder.handleCaptureEvent(.interruptionEnded(shouldResume: true))
        await recorder.interruptionResumeTask?.value
        #expect(recorder.state == .paused)
        #expect(recorder.pauseReason == .audioInterruption)
        #expect(recorder.pausedAt == interruptionTime)
        #expect(recorder.lastResumeOutcome == .autoResumeFailed)
        #expect(outcomes == [.autoResumeFailed])

        // Manual resume attempt fails once more.
        engine.failNextStarts(1)
        #expect(!recorder.resume())
        #expect(recorder.state == .paused)
        #expect(recorder.lastResumeOutcome == .failed)
        #expect(outcomes == [.autoResumeFailed, .failed])

        // Manual resume succeeds: clears pause reason/timestamp and records `.resumed`.
        #expect(recorder.resume())
        #expect(recorder.state == .recording)
        #expect(recorder.pauseReason == nil)
        #expect(recorder.pausedAt == nil)
        #expect(recorder.lastResumeOutcome == .resumed)

        // Second interruption that auto-resumes cleanly records `.autoResumed`.
        clock.advance(by: 10)
        recorder.handleCaptureEvent(.interruptionBegan)
        engine.stopBehindTheRecordersBack()
        recorder.handleCaptureEvent(.interruptionEnded(shouldResume: true))
        await recorder.interruptionResumeTask?.value
        #expect(recorder.state == .recording)
        #expect(recorder.pauseReason == nil)
        #expect(recorder.pausedAt == nil)
        #expect(recorder.lastResumeOutcome == .autoResumed)
        #expect(outcomes == [.autoResumeFailed, .failed, .resumed, .autoResumed])
    }

    @Test func routeLossSetsBannerMessageBeforeStateChangedCallbackFires() async throws {
        let engine = FakeAudioCaptureEngine()
        let sink = FakeAudioSinkWriting()
        let recorder = AudioRecorderService(engine: engine, sink: sink, stallInterval: 3_600)
        let fileName = "bg-route-\(UUID().uuidString).m4a"
        defer {
            recorder.cancel()
            AudioFileStore.delete(fileName: fileName)
        }

        try await recorder.start(fileName: fileName)

        var seenReason: AudioRecorderPauseReason?
        var seenRouteMessage: String?
        recorder.onStateChanged = { [weak recorder] state, _ in
            guard state == .paused else { return }
            seenReason = recorder?.pauseReason
            seenRouteMessage = recorder?.routeChangeMessage
        }

        recorder.handleCaptureEvent(.inputRouteLost)

        #expect(seenReason == .routeChanged)
        #expect(seenRouteMessage != nil)
        #expect(recorder.pauseReason == .routeChanged)
    }

    // MARK: - Foreground pause banner

    @Test func pauseBannerShowsTimeAndResumeActionForInvoluntaryPausesAndHidesResumeForSinkFailure() {
        let pausedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let formatTime: (Date) -> String = { _ in "12:40" }

        let interrupted = RecordingPauseBanner.resolve(.init(
            state: .paused,
            pauseReason: .audioInterruption,
            pausedAt: pausedAt,
            lastResumeOutcome: nil,
            routeChangeMessage: nil,
            storageMessage: nil
        ), formatTime: formatTime)
        #expect(interrupted?.showsResumeAction == true)
        #expect(interrupted?.message.contains("12:40") == true)

        let autoResumeFailed = RecordingPauseBanner.resolve(.init(
            state: .paused,
            pauseReason: .audioInterruption,
            pausedAt: pausedAt,
            lastResumeOutcome: .autoResumeFailed,
            routeChangeMessage: nil,
            storageMessage: nil
        ), formatTime: formatTime)
        #expect(autoResumeFailed?.showsResumeAction == true)
        #expect(autoResumeFailed?.message.contains("12:40") == true)

        let routeLost = RecordingPauseBanner.resolve(.init(
            state: .paused,
            pauseReason: .routeChanged,
            pausedAt: pausedAt,
            lastResumeOutcome: nil,
            routeChangeMessage: nil,
            storageMessage: nil
        ), formatTime: formatTime)
        #expect(routeLost?.showsResumeAction == true)
        #expect(routeLost?.message.contains("12:40") == true)

        let sinkFailure = RecordingPauseBanner.resolve(.init(
            state: .paused,
            pauseReason: .sinkFailure,
            pausedAt: pausedAt,
            lastResumeOutcome: .failed,
            routeChangeMessage: "write failed",
            storageMessage: nil
        ), formatTime: formatTime)
        #expect(sinkFailure == RecordingPauseBanner(message: "write failed", showsResumeAction: false))

        let userPause = RecordingPauseBanner.resolve(.init(
            state: .paused,
            pauseReason: .userToggle,
            pausedAt: pausedAt,
            lastResumeOutcome: nil,
            routeChangeMessage: nil,
            storageMessage: nil
        ), formatTime: formatTime)
        #expect(userPause == nil)
    }

    // MARK: - Session surfacing & Settings default

    @Test func minimizedSessionSurfacesOnInvoluntaryPauseButNotOnUserPause() async throws {
        let container = TestModelContainer.make()
        let context = container.mainContext
        let meeting = Meeting(title: "Surface Test")
        context.insert(meeting)
        try context.save()

        let engine = FakeAudioCaptureEngine()
        let recorder = AudioRecorderService(
            engine: engine,
            sink: FakeAudioSinkWriting(),
            stallInterval: 3_600,
            microphonePermission: { true }
        )
        let controller = RecordingSessionController(
            modelContext: context,
            settings: AppSettings(),
            makeViewModel: { meeting, context in
                RecorderViewModel(
                    meeting: meeting,
                    modelContext: context,
                    defaultMode: .onDevice,
                    options: RecorderOptions(alwaysUseBuiltInMic: true),
                    recorder: recorder,
                    fileFinalizer: StubRecordingFileFinalizer(result: FinalizedRecordingFile(duration: 4, fileSize: 2_048)),
                    lifecycleSaver: ScriptedRecordingLifecycleSaver()
                )
            },
            prepare: { _ in }
        )
        defer { controller.discard() }

        controller.begin(meeting: meeting)
        let viewModel = try #require(controller.viewModel)
        await viewModel.startRecording()
        controller.minimize()
        #expect(!controller.isExpanded)

        // User pause stays minimized.
        viewModel.togglePause()
        controller.surfaceIfNeeded()
        #expect(!controller.isExpanded)

        // Resume, then involuntary interruption surfaces the minimized recorder.
        viewModel.togglePause()
        recorder.handleCaptureEvent(.interruptionBegan)
        controller.handleSceneDidBecomeActive()
        #expect(controller.isExpanded)
    }

    @Test func notifyOnRecordingInterruptionDefaultsToTrueAndPersists() {
        let suiteName = "BackgroundRecordingStateTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = AppSettings(defaults: defaults)
        #expect(settings.notifyOnRecordingInterruption)

        settings.notifyOnRecordingInterruption = false
        let reloaded = AppSettings(defaults: defaults)
        #expect(!reloaded.notifyOnRecordingInterruption)
    }
}
