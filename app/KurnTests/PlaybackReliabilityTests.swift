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

    // MARK: 5. Live Activity ordering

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
