import Foundation
import KurnCore
import Testing
@testable import Kurn

@MainActor
struct SpeakerModelPresentationTests {
    @Test func promptShowsOnlyWhenSignedInMissingNotDismissedAndNotRecording() {
        #expect(SpeakerModelPrompt.isVisible(coachSignedIn: true, modelInstalled: false, dismissed: false, isRecording: false))
        #expect(!SpeakerModelPrompt.isVisible(coachSignedIn: false, modelInstalled: false, dismissed: false, isRecording: false))
        #expect(!SpeakerModelPrompt.isVisible(coachSignedIn: true, modelInstalled: true, dismissed: false, isRecording: false))
        #expect(!SpeakerModelPrompt.isVisible(coachSignedIn: true, modelInstalled: false, dismissed: true, isRecording: false))
        #expect(!SpeakerModelPrompt.isVisible(coachSignedIn: true, modelInstalled: false, dismissed: false, isRecording: true))
    }

    @Test func dismissedFlagPersistsAcrossLaunches() throws {
        let name = "SpeakerModelPresentationTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let first = AppSettings(cloudStore: InMemoryCloudKeyValueStore(), defaults: defaults)
        #expect(!first.speakerModelPromptDismissed)
        first.speakerModelPromptDismissed = true
        let second = AppSettings(cloudStore: InMemoryCloudKeyValueStore(), defaults: defaults)
        #expect(second.speakerModelPromptDismissed)
    }

    @Test func statusResolvesInstalledBeforeDownloadingBeforeFailed() {
        func status(_ installed: Bool, _ downloading: Bool, _ failed: Bool, _ fraction: Double? = nil) -> SpeakerModelStatus {
            SpeakerModelStatus(isInstalled: installed, isDownloading: downloading, fraction: fraction, hasFailed: failed)
        }
        #expect(status(false, false, false) == .notInstalled)
        #expect(status(false, true, false, 0.426) == .downloading(percent: 43))
        #expect(status(false, true, false, 7) == .downloading(percent: 100))
        #expect(status(false, true, false, nil) == .downloading(percent: 0))
        #expect(status(false, false, true) == .failed)
        #expect(status(true, false, true) == .installed)
        #expect(status(false, true, true) == .downloading(percent: 0))
        #expect(SpeakerModelStatus.failed.canDownload && SpeakerModelStatus.notInstalled.canDownload)
        #expect(!SpeakerModelStatus.installed.canDownload && !SpeakerModelStatus.downloading(percent: 1).canDownload)
    }

    @Test func sizeIsNeverInvented() {
        #expect(SpeakerModelStatus.sizeText(bytes: nil) == NSLocalizedString("speaker.size.unknown", comment: ""))
        #expect(SpeakerModelStatus.sizeText(bytes: 0) == NSLocalizedString("speaker.size.unknown", comment: ""))
        #expect(SpeakerModelStatus.sizeText(bytes: 28_500_000).contains(ByteCountFormatter.string(fromByteCount: 28_500_000, countStyle: .file)))
    }

    @Test func chineseMeetingsPutEveryOnDeviceAsrModelUnderUnsupported() {
        let groups = ASRModelGrouping.split(FluidAudioASRModel.allCases, language: .chinese)
        #expect(groups.supported.isEmpty)
        #expect(groups.unsupported == FluidAudioASRModel.allCases)
    }

    @Test func englishAndAutoDetectKeepTheirSupportedModelsAndDropNone() {
        let english = ASRModelGrouping.split(FluidAudioASRModel.allCases, language: .english)
        #expect(english.supported.count + english.unsupported.count == FluidAudioASRModel.allCases.count)
        #expect(english.supported.count == FluidAudioASRModel.allCases.count)
        let auto = ASRModelGrouping.split(FluidAudioASRModel.allCases, language: .autoDetect)
        #expect(auto.supported == [.parakeetV3, .nemotronUnified])
        #expect(auto.unsupported.contains(.bark3))
    }

    @Test func failedDownloadMarksTheLiveSpeakerModelFailedUntilTheNextAttempt() async throws {
        let name = "SpeakerModelPresentationTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = AppSettings(cloudStore: InMemoryCloudKeyValueStore(), defaults: defaults)
        let controller = ModelDownloadController(
            downloader: { _, _, _ in throw AppError.modelDownloadFailed("synthetic") },
            isStreamingDiarizationInstalled: { false },
            streamingDiarizationSizeBytes: { 0 }
        )
        controller.downloadStreamingDiarizationNow(settings: settings)
        #expect(!controller.showingStreamingDiarizationConsent, "the tap is the consent")
        let deadline = Date().addingTimeInterval(180)
        while controller.failedModelSet == nil, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(controller.streamingDiarizationStatus == .failed)
        #expect(controller.error != nil)
    }
}
