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

private final class ChangingPath: NetworkPathSnapshotProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var path = FixedPath.wifi.snapshot
    var snapshot: NetworkPathSnapshot { lock.withLock { path } }
    func change(to path: FixedPath) { lock.withLock { self.path = path.snapshot } }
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
    var failure: AppError = .modelDownloadFailed("synthetic")
    let probes = Calls()
    var removedLiveCache = false
    private(set) var controller: ModelDownloadController!

    init(signedIn: Bool = true, path: any NetworkPathSnapshotProviding = FixedPath.wifi, rejectProbe: Bool = false) throws {
        let defaults = try #require(UserDefaults(suiteName: "SpeakerModelAutoInstallTests-\(UUID().uuidString)"))
        let keychain = Keychain()
        if signedIn { keychain.set("mcs_test", for: AIProvider.meetingCoach.keychainAccount) }
        settings = AppSettings(cloudStore: InMemoryCloudKeyValueStore(), defaults: defaults,
                               credentials: CredentialStore(keychain: keychain))
        settings.diarizationEngine = .fluidAudio
        settings.fluidAudioDiarizationModel = .pyannote
        controller = ModelDownloadController(
            postMeetingBytes: { _ in 0 },
            verificationState: { _, _ in .unverified },
            localProbe: { [probes] set in
                probes.append(set)
                if rejectProbe { throw AppError.modelDownloadFailed("synthetic") }
            },
            downloader: { [calls, weak self] set, _, _ in
                calls.append(set)
                let failure = await MainActor.run { self?.failing.contains(set) == true ? self?.failure : nil }
                if let failure { throw failure }
                await MainActor.run {
                    if set == .streamingDiarization { self?.liveInstalled = true }
                    if set == .diarization { self?.pyannoteInstalled = true }
                }
            },
            isFluidAudioDiarizationInstalled: { [weak self] in $0 == .pyannote && (self?.pyannoteInstalled ?? false) },
            isStreamingDiarizationInstalled: { [weak self] in self?.liveInstalled ?? false },
            streamingDiarizationSizeBytes: { 0 },
            deleteStreamingDiarizationFiles: { [weak self] in
                self?.removedLiveCache = true
                self?.liveInstalled = false
            },
            networkPath: path
        )
    }

    func ensure(isRecording: Bool = false, now: Date = Date()) {
        controller.ensureSpeakerModels(settings: settings, isRecording: isRecording, arguments: [], now: now)
    }

    /// Mirrors ContentView: re-check after each download ends, until nothing more starts.
    func runToCompletion(now: Date = Date()) async {
        for _ in 0..<10 {
            ensure(now: now)
            guard controller.isDownloading else { return }
            await controller.activeDownloadTask?.value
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
        for harness in [try Harness(path: FixedPath.cellular), try Harness(signedIn: false)] {
            await harness.runToCompletion()
            #expect(harness.calls.all.isEmpty)
        }
        let recording = try Harness()
        recording.ensure(isRecording: true)
        #expect(!recording.controller.isDownloading && recording.calls.all.isEmpty)
    }

    @Test func installedFilesOnlyGainTheConsentWithoutANetworkCall() async throws {
        let harness = try Harness(path: FixedPath.cellular)
        harness.pyannoteInstalled = true
        harness.liveInstalled = true
        await harness.runToCompletion()
        #expect(harness.settings.fluidAudioDiarizationModelsConsented)
        #expect(harness.calls.all.isEmpty)
    }

    @Test func unverifiedFilesMustLoadBeforeConsentAndNeverDownloadToVerify() async throws {
        let harness = try Harness(path: FixedPath.cellular, rejectProbe: true)
        harness.pyannoteInstalled = true
        harness.ensure()
        #expect(harness.controller.status(for: .diarization) == .verifying)
        #expect(!harness.settings.fluidAudioDiarizationModelsConsented)
        await harness.controller.activeDownloadTask?.value
        harness.ensure()
        #expect(harness.probes.all == [.diarization])
        #expect(harness.calls.all.isEmpty)
        #expect(harness.controller.status(for: .diarization) == .needsRepair)
        #expect(harness.controller.error == nil && !harness.settings.fluidAudioDiarizationModelsConsented)
    }

    @Test func repairingUnusableFilesReplacesTheCacheBeforeReportingReady() async throws {
        let harness = try Harness(rejectProbe: true)
        harness.liveInstalled = true
        harness.ensure()
        await harness.controller.activeDownloadTask?.value
        #expect(harness.controller.streamingDiarizationStatus == .needsRepair)
        #expect(!harness.removedLiveCache && harness.calls.all.isEmpty)
        harness.controller.downloadSpeakerModel(.live, settings: harness.settings)
        await harness.controller.activeDownloadTask?.value
        #expect(harness.removedLiveCache && harness.calls.all == [.streamingDiarization])
        #expect(harness.controller.streamingDiarizationStatus == .installed)
    }

    @Test func transientFailureRetriesOnlyOnceEligibleAndOtherSuccessPreservesIt() async throws {
        let network = ChangingPath()
        let harness = try Harness(path: network)
        harness.failing = [.streamingDiarization]
        harness.failure = .networkError(URLError(.networkConnectionLost))
        await harness.runToCompletion()
        let controller = harness.controller!
        let deadline = try #require(controller.issues[.streamingDiarization]?.retryAfter)
        #expect(controller.streamingDiarizationStatus == .failed && controller.status(for: .diarization) == .installed)
        #expect(controller.statusModel == .streamingDiarization)
        harness.ensure(now: deadline.addingTimeInterval(-1))
        #expect(!controller.isDownloading)
        harness.failing = []
        network.change(to: .cellular)
        harness.ensure(now: deadline)
        #expect(!controller.isDownloading)
        network.change(to: .wifi)
        harness.ensure(now: deadline)
        await controller.activeDownloadTask?.value
        #expect(harness.calls.all == [.streamingDiarization, .diarization, .streamingDiarization])
        #expect(controller.nextSpeakerRetry == nil && controller.statusModel == nil)
    }

    @Test func cancelledRunsAreNeverAutomaticRetryCandidates() async throws {
        let harness = try Harness()
        harness.ensure()
        harness.controller.cancelDownload()
        await harness.controller.activeDownloadTask?.value
        await harness.runToCompletion()
        #expect(harness.controller.streamingDiarizationStatus == .interrupted)
        #expect(!harness.calls.all.contains(.streamingDiarization))
        #expect(harness.controller.error == nil)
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

    @Test func autoInstallWaitsForAllModelDialogs() async throws {
        let flags: [ReferenceWritableKeyPath<ModelDownloadController, Bool>] = [
            \.showingASRConsent, \.showingBatchASRConsent, \.showingDiarizationConsent, \.showingSherpaOnnxConsent,
            \.showingVADConsent, \.showingWhisperCppConsent, \.showingWhisperCppModelChoice,
            \.showingFluidAudioModelConsent, \.showingStreamingDiarizationConsent, \.showingStreamingDiarizationDeleteConfirm
        ]
        for flag in flags {
            let harness = try Harness()
            harness.controller[keyPath: flag] = true
            harness.ensure()
            #expect(!harness.controller.isDownloading)
            await harness.controller.activeDownloadTask?.value
        }
        let harness = try Harness()
        harness.controller.pendingModelDeletion = .init(id: "test", group: .vad, displayName: "test", folderNames: [], size: 0)
        harness.ensure()
        #expect(!harness.controller.isDownloading)
        await harness.controller.activeDownloadTask?.value
    }

    @Test func deleteStreamingAwaitsTransferBeforeRemovingFiles() async throws {
        let harness = try Harness()
        harness.ensure()
        let transfer = harness.controller.activeDownloadTask
        await harness.controller.confirmDeleteStreamingDiarization(settings: harness.settings)
        #expect(!harness.controller.isDownloading)
        await transfer?.value
        #expect(harness.removedLiveCache && !harness.liveInstalled)
        #expect(harness.controller.streamingDiarizationStatus == .notInstalled)
    }

    @Test func legacyFilesDoNotStartALaunchProbe() async throws {
        let harness = try Harness(path: FixedPath.cellular)
        harness.liveInstalled = true
        harness.controller.refreshSpeakerVerification()
        harness.ensure()
        #expect(!harness.controller.isDownloading)
        await harness.controller.activeDownloadTask?.value
        #expect(harness.calls.all.isEmpty)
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
        harness.controller.refreshSpeakerVerification()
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
