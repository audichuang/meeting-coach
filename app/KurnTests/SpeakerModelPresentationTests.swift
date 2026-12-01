import Foundation
import KurnCore
import Testing
@testable import Kurn

@MainActor
struct SpeakerModelPresentationTests {
    @Test func phasesKeepUnknownLengthsIndeterminate() {
        for (phase, expected): (ModelDownloadPhase, SpeakerModelStatus) in [
            (.preparing, .preparing), (.verifying, .verifying), (.compiling, .compiling), (.downloading, .downloading(percent: nil))
        ] {
            #expect(SpeakerModelStatus(progress: .init(fractionCompleted: nil, phase: phase)) == expected)
            #expect(!expected.label.isEmpty)
        }
        #expect(SpeakerModelStatus(progress: .init(fractionCompleted: 0.426, phase: .downloading)) == .downloading(percent: 43))
        for status in [SpeakerModelStatus.failed, .notInstalled, .needsRepair, .interrupted] {
            #expect(status.canDownload && !status.actionLabel.isEmpty)
        }
    }

    @Test func nonSpeakerFailureDirectsUsersToTheEnginePickerWithoutOfferingGenericRetry() {
        let controller = ModelDownloadController()
        for set in [ModelSet.vad, .sherpaOnnxDiarization, .onDeviceASR, .liveTranscriptionASR, .whisperCppASR(.base)] {
            controller.issues[set] = .init(kind: .failed)
            #expect(controller.statusLine(for: set) == [set.downloadName, SpeakerModelStatus.failed.label].joined(separator: " · "))
        }
    }

    @Test func retryBudgetAndPermanentErrors() {
        let now = Date()
        for (attempt, delay) in ([5, 30, 120, nil] as [TimeInterval?]).enumerated() {
            let issue = ModelDownloadIssue.failure(URLError(.timedOut), verifying: false, attempts: attempt, now: now)
            #expect(issue.retryAfter == delay.map { now.addingTimeInterval($0) })
            #expect(issue.kind == .network && issue.attempts == attempt + 1)
        }
        for error in [URLError(.cancelled), URLError(.badURL)] {
            let issue = ModelDownloadIssue.failure(error, verifying: false, attempts: 0, now: now)
            #expect(issue.retryAfter == nil)
            #expect(issue.kind == (error.code == .cancelled ? .interrupted : .failed))
        }
    }

    @Test func persistedIssuesArePerSetAndOnlyTheirOwnerReceivesDialogs() async throws {
        let name = "ModelDownloadHistory.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        func controller() -> ModelDownloadController {
            ModelDownloadController(historyDefaults: defaults, postMeetingBytes: { _ in 0 },
                                    downloader: { _, _, _ in throw URLError(.badURL) },
                                    isFluidAudioDiarizationInstalled: { _ in false },
                                    isStreamingDiarizationInstalled: { false }, streamingDiarizationSizeBytes: { 0 })
        }
        let first = controller()
        let owner = UUID()
        let other = UUID()
        first.claimAlerts(for: owner)
        first.requestStreamingDiarizationDownload()
        #expect(first.alertBinding(\.showingStreamingDiarizationConsent, owner: owner, hidden: false).wrappedValue)
        #expect(!first.alertBinding(\.showingStreamingDiarizationConsent, owner: other, hidden: false).wrappedValue)
        first.download(.streamingDiarization, recordingAs: .streamingDiarization, policy: .wifiOnly) {}
        await first.activeDownloadTask?.value
        let hidden = first.alertBinding(\.error, owner: other, hidden: nil)
        hidden.wrappedValue = nil
        #expect(hidden.wrappedValue == nil && first.error != nil)
        first.download(.vad, recordingAs: .vad, policy: .wifiOnly) {}
        #expect(first.streamingDiarizationStatus == .failed)
        await first.activeDownloadTask?.value
        let restored = controller()
        #expect(restored.status(for: .vad) == .failed && restored.streamingDiarizationStatus == .failed)
        #expect(restored.error == nil)
    }

    @Test func cachedVerificationRequiresMatchingFilesAndSize() {
        func live(present: Bool, bytes: Int64, verification: ModelVerificationState) -> ModelDownloadController {
            ModelDownloadController(postMeetingBytes: { _ in 0 }, verificationState: { _, _ in verification },
                                    isFluidAudioDiarizationInstalled: { _ in false },
                                    isStreamingDiarizationInstalled: { present }, streamingDiarizationSizeBytes: { bytes })
        }
        let ready = live(present: true, bytes: 64, verification: .verified(Date()))
        #expect(ready.streamingDiarizationStatus == .installed && ready.streamingDiarizationBytes == 64)
        #expect(live(present: true, bytes: 64, verification: .unverified).streamingDiarizationStatus != .installed)
        #expect(live(present: true, bytes: 63, verification: .corrupt(reason: "changed")).streamingDiarizationStatus == .needsRepair)
        #expect(live(present: false, bytes: 12, verification: .unverified).streamingDiarizationStatus == .needsRepair)
        #expect(live(present: false, bytes: 0, verification: .verified(Date())).streamingDiarizationStatus == .notInstalled)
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
        controller.downloadSpeakerModel(.live, settings: settings)
        #expect(!controller.showingStreamingDiarizationConsent, "the tap is the consent")
        await controller.activeDownloadTask?.value
        #expect(controller.streamingDiarizationStatus == .failed)
        #expect(controller.error != nil, "a manual tap shows its error")
    }
}
