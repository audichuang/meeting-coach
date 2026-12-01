//
//  PlaybackReliabilityTests.swift
//  KurnTests
//
//  Playback races found in review: pausing during an enhancement render, a
//  variant swap publishing "nothing loaded", a load finishing after stop(),
//  the audio-session hand-back, Live Activity update ordering, and the
//  post-meeting speaker-model row ignoring unrelated downloads.
//

import AVFoundation
import Foundation
import KurnCore
import Testing
@testable import Kurn

/// Stands in for `AVAudioSession.setActive`: records every call and can stall the next activation.
private actor SessionProbe {
    private(set) var calls: [Bool] = []
    private var holdNext: Bool
    private var gate: CheckedContinuation<Void, Never>?

    init(holdingNextActivation: Bool = false) { holdNext = holdingNextActivation }

    private var holdWaiter: CheckedContinuation<Void, Never>?

    func holdNextActivation() { holdNext = true }
    func release() { gate?.resume(); gate = nil }

    /// Returns once an activation is parked on the hold.
    func waitUntilHolding() async {
        if gate != nil { return }
        await withCheckedContinuation { holdWaiter = $0 }
    }

    struct Refused: Error {}
    private var failAfterHold = false
    func failHeldActivationOnRelease() { failAfterHold = true }

    func call(_ active: Bool) async throws {
        calls.append(active)
        if active, holdNext {
            holdNext = false
            await withCheckedContinuation {
                gate = $0
                holdWaiter?.resume()
                holdWaiter = nil
            }
            if failAfterHold { failAfterHold = false; throw Refused() }
        }
    }
}

/// Stands in for `AVAudioPlayer`, which hangs the CI simulator.
private final class FakePlayer: AudioPlaybackPlayer {
    weak var delegate: (any AVAudioPlayerDelegate)?
    var currentTime: TimeInterval = 0
    let duration: TimeInterval = 1
    var rate: Float = 1
    var playSucceeds = true
    func play() -> Bool { playSucceeds }
    func pause() {}
    func stop() {}
}

private struct MissingFile: Error {}

@MainActor
@Suite("Playback reliability")
struct PlaybackReliabilityTests {

    // MARK: Fixtures

    /// A player whose session and file loading are fakes; `missing` is a URL that fails to open.
    private func makePlayer(
        probe: SessionProbe = SessionProbe(),
        setPlaybackCategory: @escaping @MainActor () throws -> Void = {},
        isRecordingActive: @escaping @MainActor () -> Bool = { false },
        missing: URL? = nil,
        playSucceeds: Bool = true
    ) -> AudioPlayerService {
        AudioPlayerService(
            isRecordingActive: isRecordingActive,
            setPlaybackCategory: setPlaybackCategory,
            setSessionActive: { active, _ in try await probe.call(active) },
            makePlayer: { url, _ in
                if url == missing { throw MissingFile() }
                let fake = FakePlayer()
                fake.playSucceeds = playSucceeds
                return fake
            }
        )
    }

    // MARK: 1. Pause during enhancement

    @Test func pauseWorksWhileEnhancing() {
        #expect(PlaybackTransport.toggleAction(loadedHere: true, isPlaying: true, isEnhancing: true) == .pause)
    }

    @Test func resumingTheLoadedOriginalWorksWhileEnhancing() {
        #expect(PlaybackTransport.toggleAction(loadedHere: true, isPlaying: false, isEnhancing: true) == .resume)
    }

    @Test func loadingIsBlockedWhileEnhancing() {
        #expect(PlaybackTransport.toggleAction(loadedHere: false, isPlaying: false, isEnhancing: true) == .ignore)
        // Another recording is playing, this one is rendering: still not ours to pause.
        #expect(PlaybackTransport.toggleAction(loadedHere: false, isPlaying: true, isEnhancing: true) == .ignore)
    }

    @Test func idleToggleResumesOrLoads() {
        #expect(PlaybackTransport.toggleAction(loadedHere: true, isPlaying: false, isEnhancing: false) == .resume)
        #expect(PlaybackTransport.toggleAction(loadedHere: false, isPlaying: false, isEnhancing: false) == .load)
        #expect(PlaybackTransport.toggleAction(loadedHere: false, isPlaying: true, isEnhancing: false) == .load)
    }

    // MARK: 2. Enhancement reload

    @Test func reloadIsSkippedWhenAnotherRecordingIsLoaded() {
        #expect(PlaybackTransport.shouldReload(loadedFileName: "a.m4a", for: "a.m4a"))
        #expect(!PlaybackTransport.shouldReload(loadedFileName: "b.m4a", for: "a.m4a"))
        #expect(!PlaybackTransport.shouldReload(loadedFileName: nil, for: "a.m4a"))
    }

    @Test func refusedPlayDoesNotReportPlaying() async throws {
        let player = makePlayer(playSucceeds: false)
        try await player.load(fileName: "a.m4a")

        #expect(!player.play())
        #expect(!player.isPlaying)
        player.stop()
        #expect(!player.play(), "an unloaded service cannot begin playback")
    }

    @Test func successfulPlayReportsSuccess() async throws {
        let player = makePlayer()
        try await player.load(fileName: "a.m4a")

        #expect(player.play())
        #expect(player.isPlaying)
        player.stop()
    }

    @Test func reloadForARecordingThatIsNotLoadedDoesNothing() async throws {
        let player = makePlayer()
        try await player.load(fileName: "b.m4a")

        try await player.reload(enhanced: true, ifLoaded: "a.m4a")

        #expect(player.loadedFileName == "b.m4a")
        #expect(!player.isPlayingEnhanced)
        player.stop()
    }

    @Test func variantSwapNeverPublishesNothingLoaded() async throws {
        let probe = SessionProbe()
        let player = makePlayer(probe: probe)
        try await player.load(fileName: "a.m4a", title: "T")

        await probe.holdNextActivation()
        let swap = Task { @MainActor in try await player.reload(enhanced: true, ifLoaded: "a.m4a") }
        await probe.waitUntilHolding()
        #expect(player.loadedFileName == "a.m4a", "mid-swap the old recording stays loaded")
        await probe.release()
        try await swap.value

        #expect(player.loadedFileName == "a.m4a")
        #expect(player.isPlayingEnhanced)
        player.stop()
    }

    @Test func prepareToPlayFalseIsAFailure() throws {
        #expect(throws: AppError.self) { try AudioPlayerService.requirePrepared(false) }
        try AudioPlayerService.requirePrepared(true)
    }

    /// The enhanced copy is missing, so the swap fails; the original keeps playing.
    @Test func failedVariantSwapKeepsTheOldPlayer() async throws {
        let name = "a.m4a"
        let player = makePlayer(missing: AudioFileStore.enhancedURL(fileName: name))
        try await player.load(fileName: name, title: "T")
        player.play()

        await #expect(throws: AppError.self) { try await player.reload(enhanced: true, ifLoaded: name) }

        #expect(player.loadedFileName == name)
        #expect(!player.isPlayingEnhanced)
        #expect(player.isPlaying)
        player.stop()
    }

    @Test func refusedSwapKeepsTheOldPlayerAndReportsFailure() async throws {
        let name = "a.m4a"
        let original = FakePlayer()
        let refused = FakePlayer()
        refused.playSucceeds = false
        let player = AudioPlayerService(
            isRecordingActive: { false }, setPlaybackCategory: {}, setSessionActive: { _, _ in },
            makePlayer: { url, _ in url == AudioFileStore.enhancedURL(fileName: name) ? refused : original }
        )
        try await player.load(fileName: name)
        #expect(player.play())

        await #expect(throws: AppError.self) { try await player.reload(enhanced: true, ifLoaded: name) }

        #expect(player.loadedFileName == name)
        #expect(!player.isPlayingEnhanced)
        #expect(player.isPlaying)
        #expect(original.delegate != nil)
        player.stop()
    }

    // MARK: 3. Stale load after stop

    @Test func stopDuringLoadInstallsNothing() async throws {
        let probe = SessionProbe(holdingNextActivation: true)
        let player = makePlayer(probe: probe)

        let load = Task { @MainActor in try await player.load(fileName: "a.m4a") }
        await probe.waitUntilHolding()
        player.stop()
        await probe.release()

        do {
            try await load.value
            Issue.record("a load overtaken by stop() must not complete")
        } catch is CancellationError {
        }
        player.play()
        #expect(player.loadedFileName == nil)
        #expect(!player.isPlaying)
        #expect(player.duration == 0)
    }

    @Test func playbackCategoryIsSetBeforeTheFirstAwait() async throws {
        let probe = SessionProbe(holdingNextActivation: true)
        var categoryCalls = 0
        let player = makePlayer(probe: probe, setPlaybackCategory: { categoryCalls += 1 })

        let load = Task { @MainActor in try await player.load(fileName: "a.m4a") }
        await Task.yield()
        // Synchronously on the main actor, before activation is even reached.
        #expect(categoryCalls == 1)
        await probe.waitUntilHolding()
        await probe.release()
        try await load.value
        player.stop()
    }

    @Test func newerLoadSupersedesAnOlderOne() async throws {
        let probe = SessionProbe(holdingNextActivation: true)
        let player = makePlayer(probe: probe)

        let first = Task { @MainActor in try await player.load(fileName: "a.m4a") }
        await probe.waitUntilHolding()
        try await player.load(fileName: "b.m4a")
        await probe.release()

        #expect((try? await first.value) == nil)
        #expect(player.loadedFileName == "b.m4a")
        player.stop()
    }

    // MARK: 4. Audio session hand-back

    @Test func sessionIsHandedBackOnlyWhenThePlayerTookItAndNoRecordingRuns() {
        #expect(PlaybackTransport.shouldDeactivateSession(playerActivated: true, recordingActive: false))
        #expect(!PlaybackTransport.shouldDeactivateSession(playerActivated: false, recordingActive: false))
        #expect(!PlaybackTransport.shouldDeactivateSession(playerActivated: true, recordingActive: true))
        #expect(!PlaybackTransport.shouldDeactivateSession(playerActivated: false, recordingActive: true))
    }

    // MARK: 4b. Session ownership across overlapping loads, swaps and recording

    @Test func supersededLoadWakingAfterNewerLoadFinishedKeepsTheSession() async throws {
        let probe = SessionProbe(holdingNextActivation: true)
        let player = makePlayer(probe: probe)

        let first = Task { @MainActor in try await player.load(fileName: "a.m4a") }
        await probe.waitUntilHolding()
        try await player.load(fileName: "b.m4a")
        await probe.release()
        do {
            try await first.value
            Issue.record("the superseded load must not complete")
        } catch is CancellationError {
        }
        // A wrong hand-back would be a fire-and-forget task; give it the chance to run.
        try? await Task.sleep(for: .milliseconds(50))

        #expect(player.loadedFileName == "b.m4a")
        #expect(await probe.calls == [true, true], "A waking late must not deactivate the session B holds")
        player.stop()
    }

    /// A swap that fails only after a newer load took over must read as cancelled, so the
    /// caller neither flips the saved preference nor flags a failure for the newer request.
    @Test func staleSwapFailureSurfacesAsCancellation() async throws {
        let probe = SessionProbe()
        let player = makePlayer(probe: probe)
        try await player.load(fileName: "a.m4a")

        await probe.holdNextActivation()
        await probe.failHeldActivationOnRelease()
        let swapA = Task { @MainActor in try await player.reload(enhanced: true, ifLoaded: "a.m4a") }
        await probe.waitUntilHolding()
        // A newer request (another recording) takes over while A is still in flight.
        try await player.load(fileName: "b.m4a")
        await probe.release()

        do {
            try await swapA.value
            Issue.record("the stale swap must not complete")
        } catch is CancellationError {
        } catch {
            Issue.record("a stale failure must surface as CancellationError, got \(error)")
        }
        player.stop()
    }

    @Test func variantSwapKeepsControlsWorkingAndHonoursPauseAndSeekMadeDuringIt() async throws {
        let probe = SessionProbe()
        let player = makePlayer(probe: probe)
        try await player.load(fileName: "a.m4a")
        player.play()
        #expect(player.isPlaying)

        await probe.holdNextActivation()
        let swap = Task { @MainActor in try await player.reload(enhanced: true, ifLoaded: "a.m4a") }
        await probe.waitUntilHolding()
        player.seek(to: 0.5)
        #expect(abs(player.currentTime - 0.5) < 0.01, "seek during a swap must not be dropped")
        player.pause()
        #expect(!player.isPlaying)
        await probe.release()
        try await swap.value

        #expect(player.isPlayingEnhanced)
        #expect(!player.isPlaying, "a pause made during the swap wins over the old play state")
        #expect(abs(player.currentTime - 0.5) < 0.01)
        player.stop()
    }

    @Test func playTappedDuringVariantSwapStartsTheNewPlayer() async throws {
        let probe = SessionProbe()
        let player = makePlayer(probe: probe)
        try await player.load(fileName: "a.m4a")

        await probe.holdNextActivation()
        let swap = Task { @MainActor in try await player.reload(enhanced: true, ifLoaded: "a.m4a") }
        await probe.waitUntilHolding()
        player.play()
        await probe.release()
        try await swap.value

        #expect(player.isPlayingEnhanced)
        #expect(player.isPlaying)
        player.stop()
    }

    @Test func recordingTakingTheSessionClearsPlayerOwnership() async throws {
        let probe = SessionProbe()
        var recording = false
        let player = makePlayer(probe: probe, isRecordingActive: { recording })
        try await player.load(fileName: "a.m4a")

        recording = true
        player.stop()
        recording = false
        player.stop()
        try? await Task.sleep(for: .milliseconds(50))

        #expect(await probe.calls == [true], "a stop after recording ended must not deactivate the recorder's session")
    }

    // MARK: 5. Live Activity ordering

    @MainActor final class UpdateLog {
        var entries: [String] = []
    }

    @Test func controllerAndIntentWritesShareOneOrderedChain() async {
        let log = UpdateLog()
        let controller = LockScreenRecordingController(applyUpdate: { content in
            let tag = "update\(content.state.highlightCount)"
            log.entries.append("\(tag) begin")
            for _ in 0..<5 { await Task.yield() }
            log.entries.append("\(tag) end")
        })
        func push(_ n: Int) {
            controller.pushUpdate(state: .recording, elapsed: 1, highlightCount: n, staleDate: nil)
        }
        push(1)
        push(2)
        await ActivityUpdateChain.shared.run { log.entries.append("intent") }
        push(3)
        await ActivityUpdateChain.shared.run { log.entries.append("drain") }

        #expect(log.entries == [
            "update1 begin", "update1 end", "update2 begin", "update2 end", "intent",
            "update3 begin", "update3 end", "drain"
        ])
    }

    @Test func anActivityCreatedWhileAnEndIsQueuedIsNotTargeted() async {
        let log = UpdateLog()
        var activities = ["old"]
        // Hold the chain so the end waits behind it.
        let gate = ActivityUpdateChain.shared.enqueue { for _ in 0..<5 { await Task.yield() } }
        // Captured now, as the intent does before entering the chain.
        let end = Task { @MainActor [activities] in
            await ActivityUpdateChain.shared.run(on: activities) { log.entries.append(contentsOf: $0) }
        }
        await Task.yield()
        activities.append("new") // a recording started after the end was requested
        await gate.value
        await end.value
        #expect(log.entries == ["old"])
    }

    @Test func olderActivityUpdateIsDroppedAfterANewerOneApplied() {
        var sequence = ActivityUpdateSequence()
        let renewal = sequence.issue()
        let paused = sequence.issue()
        let pausedApplied = sequence.shouldApply(paused)
        let renewalApplied = sequence.shouldApply(renewal)
        #expect(pausedApplied)
        #expect(!renewalApplied, "a freshness renewal queued before the pause must not overwrite it")
    }

    @Test func activityUpdatesApplyInIssueOrder() {
        var sequence = ActivityUpdateSequence()
        let tickets = (0..<3).map { _ in sequence.issue() }
        let applied = tickets.map { sequence.shouldApply($0) }
        let repeated = sequence.shouldApply(tickets[2])
        #expect(applied == [true, true, true])
        #expect(!repeated, "the same ticket never applies twice")
    }

    // MARK: 6. Post-meeting speaker row

    private func postMeeting(
        _ model: FluidAudioDiarizationModel,
        installed: Bool = false,
        downloading: ModelSet? = nil,
        failed: ModelSet? = nil
    ) -> SpeakerModelStatus {
        let controller = ModelDownloadController(postMeetingBytes: { _ in 0 }, isFluidAudioDiarizationInstalled: { _ in false })
        if installed { controller.installedSpeakerSizes[model.requiredModelSet] = 1024 }
        if let failed { controller.issues[failed] = .init(kind: .failed) }
        controller.downloadingModel = downloading
        controller.downloadProgress = .init(fractionCompleted: 0.5, phase: .downloading)
        return controller.status(for: model.requiredModelSet)
    }

    @Test func unrelatedDownloadsDoNotShowOnThePostMeetingRow() {
        for other in [ModelSet.vad, .sherpaOnnxDiarization, .streamingDiarization, .onDeviceASR] {
            #expect(postMeeting(.pyannote, downloading: other) == .notInstalled)
            #expect(postMeeting(.pyannote, failed: other) == .notInstalled)
        }
        #expect(postMeeting(.pyannote, downloading: FluidAudioDiarizationModel.nemotron3.requiredModelSet) == .notInstalled)
    }

    @Test func postMeetingRowTracksItsOwnModelSet() {
        for model in [FluidAudioDiarizationModel.pyannote, .nemotron3] {
            #expect(postMeeting(model, downloading: model.requiredModelSet) == .downloading(percent: 50))
            #expect(postMeeting(model, failed: model.requiredModelSet) == .failed)
            #expect(postMeeting(model, installed: true, downloading: model.requiredModelSet) == .downloading(percent: 50))
        }
    }
}
