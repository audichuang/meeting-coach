//
//  PlaybackReliabilityTests.swift
//  KurnTests
//
//  Playback races found in review: pausing during an enhancement render, a
//  variant swap publishing "nothing loaded", a load finishing after stop(),
//  the audio-session hand-back, Live Activity update ordering, and the
//  post-meeting speaker-model row ignoring unrelated downloads.
//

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

    var isHolding: Bool { gate != nil }
    func holdNextActivation() { holdNext = true }
    func release() { gate?.resume(); gate = nil }

    struct Refused: Error {}
    private var failAfterHold = false
    func failHeldActivationOnRelease() { failAfterHold = true }

    func call(_ active: Bool) async throws {
        calls.append(active)
        if active, holdNext {
            holdNext = false
            await withCheckedContinuation { gate = $0 }
            if failAfterHold { failAfterHold = false; throw Refused() }
        }
    }
}

@MainActor
@Suite("Playback reliability")
struct PlaybackReliabilityTests {

    // MARK: Fixtures

    /// One second of 8 kHz mono silence, written where `AudioFileStore` resolves it.
    private func makeRecording(enhanced: Bool = false) throws -> String {
        let fileName = "kurn-test-\(UUID().uuidString).wav"
        let samples = 8000
        var data = Data()
        func le<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8)); le(UInt32(36 + samples * 2))
        data.append(contentsOf: Array("WAVEfmt ".utf8)); le(UInt32(16)); le(UInt16(1)); le(UInt16(1))
        le(UInt32(8000)); le(UInt32(16000)); le(UInt16(2)); le(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); le(UInt32(samples * 2))
        data.append(Data(count: samples * 2))
        try data.write(to: AudioFileStore.ensureRecordingsDirectory().appendingPathComponent(fileName))
        if enhanced {
            try data.write(to: AudioFileStore.ensureEnhancedDirectory().appendingPathComponent(fileName))
        }
        return fileName
    }

    private func remove(_ fileName: String) {
        AudioFileStore.delete(fileName: fileName)
        try? FileManager.default.removeItem(at: AudioFileStore.enhancedURL(fileName: fileName))
    }

    // MARK: 1. Pause during enhancement

    @Test func pauseWorksWhileEnhancing() {
        #expect(PlaybackTransport.toggleAction(loadedHere: true, isPlaying: true, isEnhancing: true) == .pause)
    }

    @Test func startingOrReloadingIsBlockedWhileEnhancing() {
        #expect(PlaybackTransport.toggleAction(loadedHere: true, isPlaying: false, isEnhancing: true) == .ignore)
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

    @Test func reloadForARecordingThatIsNotLoadedDoesNothing() async throws {
        let a = try makeRecording(enhanced: true)
        let b = try makeRecording(enhanced: true)
        defer { remove(a); remove(b) }
        let player = AudioPlayerService(isRecordingActive: { false })
        try await player.load(fileName: b)

        try await player.reload(enhanced: true, ifLoaded: a)

        #expect(player.loadedFileName == b)
        #expect(!player.isPlayingEnhanced)
        player.stop()
    }

    @Test func variantSwapNeverPublishesNothingLoaded() async throws {
        let name = try makeRecording(enhanced: true)
        defer { remove(name) }
        let player = AudioPlayerService(isRecordingActive: { false })
        try await player.load(fileName: name, title: "T")

        var finished = false
        let swap = Task { @MainActor in
            defer { finished = true }
            try await player.reload(enhanced: true, ifLoaded: name)
        }
        var samples = 0
        while !finished {
            #expect(player.loadedFileName == name)
            samples += 1
            await Task.yield()
        }
        try await swap.value
        #expect(player.loadedFileName == name)
        #expect(player.isPlayingEnhanced)
        #expect(samples > 0)
        player.stop()
    }

    @Test func prepareToPlayFalseIsAFailure() throws {
        #expect(throws: AppError.self) { try AudioPlayerService.requirePrepared(false) }
        try AudioPlayerService.requirePrepared(true)
    }

    /// The enhanced copy is missing, so the swap fails; the original keeps playing.
    @Test func failedVariantSwapKeepsTheOldPlayer() async throws {
        let name = try makeRecording()
        defer { remove(name) }
        let player = AudioPlayerService(isRecordingActive: { false })
        try await player.load(fileName: name, title: "T")
        player.play()

        await #expect(throws: AppError.self) { try await player.reload(enhanced: true, ifLoaded: name) }

        #expect(player.loadedFileName == name)
        #expect(!player.isPlayingEnhanced)
        #expect(player.isPlaying)
        player.stop()
    }

    // MARK: 3. Stale load after stop

    @Test func stopDuringLoadInstallsNothing() async throws {
        let name = try makeRecording()
        defer { remove(name) }
        let player = AudioPlayerService(isRecordingActive: { false })

        let load = Task { @MainActor in try await player.load(fileName: name) }
        await Task.yield()
        player.stop()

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

    @Test func newerLoadSupersedesAnOlderOne() async throws {
        let a = try makeRecording()
        let b = try makeRecording()
        defer { remove(a); remove(b) }
        let player = AudioPlayerService(isRecordingActive: { false })

        let first = Task { @MainActor in try await player.load(fileName: a) }
        await Task.yield()
        try await player.load(fileName: b)

        #expect((try? await first.value) == nil)
        #expect(player.loadedFileName == b)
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

    private func waitUntil(_ what: String, _ condition: @MainActor () async -> Bool) async {
        for _ in 0..<500 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("timed out waiting for \(what)")
    }

    @Test func supersededLoadWakingAfterNewerLoadFinishedKeepsTheSession() async throws {
        let a = try makeRecording()
        let b = try makeRecording()
        defer { remove(a); remove(b) }
        let probe = SessionProbe(holdingNextActivation: true)
        let player = AudioPlayerService(isRecordingActive: { false }, setSessionActive: { active, _ in try await probe.call(active) })

        let first = Task { @MainActor in try await player.load(fileName: a) }
        await waitUntil("A to reach setActive") { await probe.isHolding }
        try await player.load(fileName: b)
        await probe.release()
        do {
            try await first.value
            Issue.record("the superseded load must not complete")
        } catch is CancellationError {
        }
        try? await Task.sleep(for: .milliseconds(50))

        #expect(player.loadedFileName == b)
        #expect(await probe.calls == [true, true], "A waking late must not deactivate the session B holds")
        player.stop()
    }

    /// A swap that fails only after a newer load took over must read as cancelled, so the
    /// caller neither flips the saved preference nor flags a failure for the newer request.
    @Test func staleSwapFailureSurfacesAsCancellation() async throws {
        let name = try makeRecording(enhanced: true)
        let other = try makeRecording()
        defer { remove(name); remove(other) }
        let probe = SessionProbe()
        let player = AudioPlayerService(isRecordingActive: { false }, setSessionActive: { active, _ in try await probe.call(active) })
        try await player.load(fileName: name)

        await probe.holdNextActivation()
        await probe.failHeldActivationOnRelease()
        let swapA = Task { @MainActor in try await player.reload(enhanced: true, ifLoaded: name) }
        await waitUntil("swap A to reach setActive") { await probe.isHolding }
        // A newer request (another recording) takes over while A is still in flight.
        try await player.load(fileName: other)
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
        let name = try makeRecording(enhanced: true)
        defer { remove(name) }
        let probe = SessionProbe()
        let player = AudioPlayerService(isRecordingActive: { false }, setSessionActive: { active, _ in try await probe.call(active) })
        try await player.load(fileName: name)
        player.play()
        #expect(player.isPlaying)

        await probe.holdNextActivation()
        let swap = Task { @MainActor in try await player.reload(enhanced: true, ifLoaded: name) }
        await waitUntil("the swap to start") { await probe.isHolding }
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
        let name = try makeRecording(enhanced: true)
        defer { remove(name) }
        let probe = SessionProbe()
        let player = AudioPlayerService(isRecordingActive: { false }, setSessionActive: { active, _ in try await probe.call(active) })
        try await player.load(fileName: name)

        await probe.holdNextActivation()
        let swap = Task { @MainActor in try await player.reload(enhanced: true, ifLoaded: name) }
        await waitUntil("the swap to start") { await probe.isHolding }
        player.play()
        await probe.release()
        try await swap.value

        #expect(player.isPlayingEnhanced)
        #expect(player.isPlaying)
        player.stop()
    }

    @Test func recordingTakingTheSessionClearsPlayerOwnership() async throws {
        let name = try makeRecording()
        defer { remove(name) }
        let probe = SessionProbe()
        var recording = false
        let player = AudioPlayerService(isRecordingActive: { recording }, setSessionActive: { active, _ in try await probe.call(active) })
        try await player.load(fileName: name)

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
        .postMeeting(model: model, isInstalled: installed, downloadingModel: downloading, failedModelSet: failed, fraction: 0.5)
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
            #expect(postMeeting(model, installed: true, downloading: model.requiredModelSet) == .installed)
        }
    }
}
