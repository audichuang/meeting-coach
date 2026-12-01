//
//  SpeakerModelAutoInstallTests.swift
//  KurnTests
//
//  The coach fetches both speaker models on its own (decisions.md
//  2026-12-01): the pure next-step decision, and the controller with a
//  scripted downloader, a fixed network path and an in-memory Keychain.
//

import Foundation
import KurnCore
import Testing
@testable import Kurn

private struct FixedPath: NetworkPathSnapshotProviding {
    var snapshot: NetworkPathSnapshot
    static let wifi = FixedPath(snapshot: NetworkPathSnapshot(isExpensive: false, isConstrained: false))
    static let cellular = FixedPath(snapshot: NetworkPathSnapshot(isExpensive: true, isConstrained: false))
}

private final class Keychain: KeychainAccessing, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String] = [:]
    func get(_ account: String) -> KeychainReadOutcome {
        lock.withLock { storage[account].map { .found($0) } ?? .absent }
    }
    @discardableResult func set(_ value: String, for account: String) -> KeychainWriteOutcome {
        lock.withLock { storage[account] = value }
        return .success
    }
    @discardableResult func delete(_ account: String) -> KeychainWriteOutcome {
        lock.withLock { storage[account] = nil }
        return .success
    }
}

private final class Calls: @unchecked Sendable {
    private let lock = NSLock()
    private var sets: [ModelSet] = []
    var all: [ModelSet] { lock.withLock { sets } }
    func append(_ set: ModelSet) { lock.withLock { sets.append(set) } }
}

@MainActor
private final class Harness {
    let calls = Calls()
    let settings: AppSettings
    var liveInstalled = false
    var pyannoteInstalled = false
    var failing: [ModelSet] = []
    private(set) var controller: ModelDownloadController!

    init(signedIn: Bool = true, path: FixedPath = .wifi) throws {
        let defaults = try #require(UserDefaults(suiteName: "SpeakerModelAutoInstallTests-\(UUID().uuidString)"))
        let keychain = Keychain()
        if signedIn { keychain.set("mcs_test", for: AIProvider.meetingCoach.keychainAccount) }
        settings = AppSettings(cloudStore: InMemoryCloudKeyValueStore(), defaults: defaults,
                               credentials: CredentialStore(keychain: keychain))
        settings.diarizationEngine = .fluidAudio
        settings.fluidAudioDiarizationModel = .pyannote
        controller = ModelDownloadController(
            downloader: { [calls, weak self] set, _, _ in
                calls.append(set)
                let fails = await MainActor.run { self?.failing.contains(set) ?? false }
                if fails { throw AppError.modelDownloadFailed("synthetic") }
                await MainActor.run {
                    if set == .streamingDiarization { self?.liveInstalled = true }
                    if set == .diarization { self?.pyannoteInstalled = true }
                }
            },
            isFluidAudioDiarizationInstalled: { [weak self] in $0 == .pyannote && (self?.pyannoteInstalled ?? false) },
            isStreamingDiarizationInstalled: { [weak self] in self?.liveInstalled ?? false },
            streamingDiarizationSizeBytes: { 0 },
            networkPath: path
        )
    }

    func ensure(isRecording: Bool = false) {
        controller.ensureSpeakerModels(settings: settings, isRecording: isRecording, arguments: [])
    }

    /// Mirrors ContentView: re-check after each download ends, until nothing more starts.
    func runToCompletion() async {
        for _ in 0..<10 {
            ensure()
            guard controller.isDownloading else { return }
            while controller.isDownloading { await Task.yield() }
        }
    }
}

@MainActor
struct SpeakerModelAutoInstallTests {
    private func state(
        signedIn: Bool = true, uiTest: Bool = false, optedOut: Bool = false, recording: Bool = false,
        downloading: Bool = false, blocked: Bool = false, live: Bool = false, postNeeded: Bool = true,
        failed: Set<SpeakerModelAutoInstall> = []
    ) -> SpeakerModelAutoInstall.State {
        .init(coachSignedIn: signedIn, isUITest: uiTest, optedOut: optedOut, isRecording: recording,
              isDownloading: downloading, networkBlocked: blocked, liveInstalled: live,
              postMeetingNeeded: postNeeded, failed: failed)
    }

    @Test func liveComesFirstThenPostMeeting() {
        #expect(SpeakerModelAutoInstall.next(state()) == .live)
        #expect(SpeakerModelAutoInstall.next(state(live: true)) == .postMeeting)
        #expect(SpeakerModelAutoInstall.next(state(live: true, postNeeded: false)) == nil)
    }

    @Test func nothingStartsUnlessEveryGateIsOpen() {
        for blocked in [state(signedIn: false), state(uiTest: true), state(optedOut: true), state(recording: true),
                        state(downloading: true), state(blocked: true)] {
            #expect(SpeakerModelAutoInstall.next(blocked) == nil)
        }
    }

    @Test func aFailedModelIsSkippedSoTheOtherStillRuns() {
        #expect(SpeakerModelAutoInstall.next(state(failed: [.live])) == .postMeeting)
        #expect(SpeakerModelAutoInstall.next(state(failed: [.live, .postMeeting])) == nil)
    }

    @Test func onWifiBothModelsDownloadInOrderAndThePipelineCanUseThem() async throws {
        let harness = try Harness()
        await harness.runToCompletion()
        #expect(harness.calls.all == [.streamingDiarization, .diarization])
        #expect(harness.settings.fluidAudioDiarizationModelsConsented)
        #expect(harness.settings.diarizationEngine == .fluidAudio)
        #expect(!harness.controller.showingDiarizationConsent && !harness.controller.showingStreamingDiarizationConsent)
    }

    @Test func cellularSignedOutOrRecordingDownloadsNothing() async throws {
        for harness in [try Harness(path: .cellular), try Harness(signedIn: false)] {
            await harness.runToCompletion()
            #expect(harness.calls.all.isEmpty)
        }
        let recording = try Harness()
        recording.ensure(isRecording: true)
        #expect(!recording.controller.isDownloading && recording.calls.all.isEmpty)
    }

    @Test func installedFilesOnlyGainTheConsentWithoutANetworkCall() async throws {
        let harness = try Harness(path: .cellular)
        harness.pyannoteInstalled = true
        harness.liveInstalled = true
        harness.ensure()
        #expect(harness.settings.fluidAudioDiarizationModelsConsented)
        #expect(harness.calls.all.isEmpty)
    }

    @Test func anAutomaticFailureIsSilentAndNotRetriedButAManualTapIsShown() async throws {
        let harness = try Harness()
        harness.failing = [.streamingDiarization]
        await harness.runToCompletion()
        #expect(harness.calls.all == [.streamingDiarization, .diarization], "the failed model is not retried")
        #expect(harness.controller.error == nil, "no alert for a download nobody asked for")

        harness.controller.downloadSpeakerModel(.live, settings: harness.settings)
        while harness.controller.isDownloading { await Task.yield() }
        #expect(harness.controller.error != nil)
    }

    @Test func otherDiarizersTheUserPickedAreLeftAlone() async throws {
        let harness = try Harness()
        harness.settings.diarizationEngine = .heuristic
        await harness.runToCompletion()
        #expect(harness.calls.all == [.streamingDiarization])
        #expect(harness.settings.diarizationEngine == .heuristic)
    }

    @Test func deletingTheLiveModelStopsAutomaticDownloadsUntilAManualTap() async throws {
        let harness = try Harness()
        harness.liveInstalled = true
        harness.pyannoteInstalled = true
        harness.settings.fluidAudioDiarizationModelsConsented = true
        harness.controller.refreshStreamingDiarizationState()
        harness.liveInstalled = false
        harness.controller.confirmDeleteStreamingDiarization(settings: harness.settings)
        await harness.runToCompletion()
        #expect(harness.calls.all.isEmpty)

        harness.controller.downloadSpeakerModel(.live, settings: harness.settings)
        while harness.controller.isDownloading { await Task.yield() }
        #expect(!harness.settings.speakerModelsAutoInstallOff)
        #expect(harness.calls.all == [.streamingDiarization])
    }

    @Test func optOutPersistsAcrossLaunches() throws {
        let name = "SpeakerModelAutoInstallTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let first = AppSettings(cloudStore: InMemoryCloudKeyValueStore(), defaults: defaults)
        #expect(!first.speakerModelsAutoInstallOff)
        first.speakerModelsAutoInstallOff = true
        #expect(AppSettings(cloudStore: InMemoryCloudKeyValueStore(), defaults: defaults).speakerModelsAutoInstallOff)
    }
}
