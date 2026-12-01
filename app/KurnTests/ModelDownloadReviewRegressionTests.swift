import CoreML
import Foundation
#if canImport(FluidAudio)
import FluidAudio
#endif
import KurnCore
import Testing
@testable import Kurn

@MainActor
struct ModelDownloadReviewRegressionTests {
    private func settings() throws -> AppSettings {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        return AppSettings(cloudStore: InMemoryCloudKeyValueStore(), defaults: defaults)
    }

    @Test func legacyCacheIsReadyWithoutSizeBasedRepairOrLaunchLoad() throws {
        let settings = try settings()
        var liveBytes: Int64 = 123
        let controller = ModelDownloadController(
            postMeetingBytes: { _ in 42 },
            isFluidAudioDiarizationInstalled: { $0 == .pyannote },
            isStreamingDiarizationInstalled: { true }, streamingDiarizationSizeBytes: { liveBytes }
        )
        controller.ensureSpeakerModels(settings: settings, isRecording: false)
        #expect(controller.streamingDiarizationStatus == .installed)
        #expect(controller.status(for: .diarization) == .installed)
        #expect(controller.streamingDiarizationBytes == 123)
        #expect(!controller.isDownloading)
        liveBytes = 150
        controller.refreshSpeakerInstallations()
        #expect(controller.streamingDiarizationStatus == .installed && controller.streamingDiarizationBytes == 150)
    }

    @Test func actualLiveModelLoadFailureOffersRepair() async {
        let controller = ModelDownloadController(runtimeFailureCenter: .default,
                                                 isStreamingDiarizationInstalled: { true }, streamingDiarizationSizeBytes: { 123 })
        #expect(controller.streamingDiarizationStatus == .installed)
        let service = LiveSpeakerDiarizationService(isInstalled: { true }, engineFactory: { throw CocoaError(.fileReadCorruptFile) })
        await service.start()
        #expect(controller.streamingDiarizationStatus == .needsRepair)
        #expect(controller.error == nil)
    }

    @Test func frameworkCancellationAloneDoesNotClassifyAsUserInterruption() async {
        let controller = ModelDownloadController(downloader: { _, _, _ in throw URLError(.cancelled) })
        controller.download(.vad, recordingAs: .vad, policy: .wifiOnly) {}
        await controller.activeDownloadTask?.value
        #expect(controller.issues[.vad]?.kind == .failed)
    }

    @Test func failedPostDownloadVerificationOffersRepair() async {
        let controller = ModelDownloadController(downloader: { _, _, progress in
            progress(.init(fractionCompleted: nil, phase: .verifying))
            throw CocoaError(.fileReadCorruptFile)
        }, isStreamingDiarizationInstalled: { false }, streamingDiarizationSizeBytes: { 0 })
        controller.download(.streamingDiarization, recordingAs: .streamingDiarization, policy: .wifiOnly) {}
        await controller.activeDownloadTask?.value
        #expect(controller.streamingDiarizationStatus == .needsRepair)
    }

    #if canImport(FluidAudio)
    @Test func onlyModelLoadErrorsFromSpeakerDownloadsOfferRepair() {
        let native = NSError(domain: MLModelError.errorDomain, code: 0)
        for error: Error in [native, SortformerError.modelLoadFailed("fixture"), Nemotron3Error.modelLoadFailed("fixture"),
                             OfflineDiarizationError.modelNotLoaded("fixture")] {
            #expect(SpeakerModelLoadFailure.fromDownload(.streamingDiarization, error: error) != nil)
        }
        #expect(SpeakerModelLoadFailure.fromDownload(.vad, error: native) == nil)
        #expect(SpeakerModelLoadFailure.fromDownload(.diarization, error: URLError(.timedOut)) == nil)
    }
    #endif

    @Test func newLaunchCanRetryAndStartingWorkIsNotACancellation() async throws {
        func launch() -> ModelDownloadController {
            ModelDownloadController(downloader: { _, _, _ in throw URLError(.badURL) })
        }
        let first = launch()
        first.download(.vad, recordingAs: .vad, policy: .wifiOnly) {}
        #expect(first.issues[.vad] == nil)
        await first.activeDownloadTask?.value
        #expect(first.issues[.vad]?.kind == .failed)
        #expect(launch().issues[.vad] == nil)
    }

    @Test func changingVariantOrEngineClearsOnlySupersededIssues() throws {
        let controller = ModelDownloadController(isWhisperCppInstalled: { _ in true })
        let settings = try settings()
        controller.issues = [.whisperCppASR(.base): .init(kind: .failed), .vad: .init(kind: .failed)]
        controller.selectWhisperCppModel(.small, settings: settings)
        #expect(controller.issues[.whisperCppASR(.base)] == nil && controller.issues[.vad] != nil)
        controller.issues[.sherpaOnnxDiarization] = .init(kind: .failed)
        controller.selectDiarizationEngine(.heuristic, settings: settings)
        #expect(controller.issues[.sherpaOnnxDiarization] == nil && controller.issues[.vad] != nil)
    }

    @Test func languageDetectorFailureSurvivesAnUnrelatedASRSelection() async throws {
        let controller = ModelDownloadController(downloader: { _, _, _ in throw URLError(.badURL) },
                                                 isFluidAudioASRInstalled: { _ in false })
        let settings = try settings()
        controller.selectLanguageDetectionEngine(.fluidAudioLID, settings: settings)
        controller.confirmBatchASR(settings: settings)
        await controller.activeDownloadTask?.value
        controller.selectTranscriptionEngine(.appleSpeech, settings: settings, transcriptionProviders: [])
        #expect(controller.issues[.onDeviceASR]?.kind == .failed)
        controller.selectLanguageDetectionEngine(.byTranscriber, settings: settings)
        #expect(controller.issues[.onDeviceASR] == nil)
    }

    @Test func deletingOneVariantKeepsOtherFailuresInTheSameFolderGroup() async throws {
        try await withFluidAudioDownloadHarness { harness in
            let controller = harness.controller
            let entry = try harness.modelEntry(.fluidAudioASR, folders: [FluidAudioASRModel.bark3.folderName])
            controller.issues = [.fluidAudioASR(.bark3): .init(kind: .failed), .fluidAudioASR(.phonon2): .init(kind: .failed),
                                 .fluidAudioUnifiedStreaming: .init(kind: .failed)]
            await controller.deleteModel(entry, settings: harness.settings)
            #expect(controller.issues[.fluidAudioASR(.bark3)] == nil)
            #expect(controller.issues[.fluidAudioASR(.phonon2)] != nil && controller.issues[.fluidAudioUnifiedStreaming] != nil)
        }
    }

    @Test func deletingNemotronLeavesAutomaticSpeakerDownloadsEnabled() async throws {
        try await withFluidAudioDownloadHarness { harness in
            let set = ModelSet.fluidAudioDiarization(.nemotron3)
            harness.controller.issues[set] = .init(kind: .failed)
            let model = try harness.modelEntry(.nemotronDiarization, folders: ["synthetic-absent"])
            await harness.controller.deleteModel(model, settings: harness.settings)
            #expect(!harness.settings.speakerModelsAutoInstallOff)
            #expect(harness.controller.issues[set] == nil)
        }
    }

    @Test func deletingInFlightSetWinsOverConsentAndClearsFailure() async throws {
        try await withFluidAudioDownloadHarness { harness in
            let (started, signal) = AsyncStream<Void>.makeStream()
            let (waiting, release) = AsyncStream<Void>.makeStream()
            let controller = ModelDownloadController(downloader: { _, _, _ in
                signal.finish()
                for await _ in waiting {}
                // Even when cancelled, this downloader returns success.
            })
            controller.issues[.vad] = .init(kind: .failed)
            let model = try harness.modelEntry(.vad, folders: ["synthetic-absent"])
            controller.pendingVADEngine = .fluidAudio
            controller.confirmVAD(settings: harness.settings)
            for await _ in started {}
            let transfer = controller.activeDownloadTask
            await controller.deleteModel(model, settings: harness.settings)
            #expect(!controller.isDownloading)
            release.finish()
            await transfer?.value
            #expect(!harness.settings.fluidAudioVADModelsConsented)
            #expect(controller.issues[.vad] == nil)
            controller.issues[.vad] = .init(kind: .failed)
            await controller.deleteModel(model, settings: harness.settings)
            #expect(controller.issues[.vad] == nil)
        }
    }

    @Test func recreatedRecorderHintPresentsOriginalOwnersError() throws {
        let meeting = Meeting(title: "Synthetic")
        let container = TestModelContainer.make()
        container.mainContext.insert(meeting)
        let session = MeetingCoachSession(
            meeting: meeting, modelContext: container.mainContext,
            configuration: MeetingCoachConfiguration(userName: "", budgetUSD: 10, backend: .test), elapsed: { 0 }
        )
        let controller = ModelDownloadController()
        let first = MeetingCoachSpeakerHint(coach: session)
        controller.claimAlerts(for: first.downloadAlertOwner)
        controller.error = .modelDownloadFailed("synthetic")
        let recreated = MeetingCoachSpeakerHint(coach: session)
        #expect(controller.alertBinding(\.error, owner: recreated.downloadAlertOwner, hidden: nil).wrappedValue != nil)
    }
}
