import Foundation
import KurnCore

extension ModelDownloadController {
    func claimAlerts(for owner: UUID) {
        guard alertOwner != owner, !isDownloading else { return }
        alertOwner = owner
        error = nil
        showingASRConsent = false
        showingBatchASRConsent = false
        showingDiarizationConsent = false
        showingSherpaOnnxConsent = false
        showingVADConsent = false
        showingWhisperCppConsent = false
        showingWhisperCppModelChoice = false
        showingFluidAudioModelConsent = false
        showingStreamingDiarizationConsent = false
        showingStreamingDiarizationDeleteConfirm = false
        pendingTranscriptionEngine = nil
        pendingLanguageDetectionEngine = nil
        pendingDiarizationEngine = nil
        pendingWhisperCppModel = nil
        pendingFluidAudioSelection = nil
        pendingVADEngine = nil
    }

    func download(
        _ set: ModelSet,
        recordingAs group: ModelStore.ModelGroup,
        policy: LargeTransferPolicy,
        automatic: Bool = false,
        onSuccess: @escaping @MainActor () -> Void,
        cleanup: @escaping @MainActor () -> Void = {}
    ) {
        guard !isDownloading else { return }
        let previous = issues[set]
        if previous?.kind == .repair {
            do { try policy.validate(networkPath.snapshot) } catch {
                if !automatic { self.error = .networkPolicyRestricted }
                return
            }
        }
        downloadingModel = set
        downloadProgress = ModelDownloadStatus(fractionCompleted: 0, phase: .preparing)
        activeDownloadTask = Task {
            let background = BackgroundActivity()
            background.begin(name: "ai.kurn.modelDownload")
            defer {
                background.end()
                cleanup()
                downloadingModel = nil
                downloadProgress = nil
                activeDownloadTask = nil
                completedTransfers += 1
                refreshInstalledModels()
            }
            do {
                try Task.checkCancellation()
                if previous?.kind == .repair {
                    if set == .streamingDiarization { deleteStreamingDiarizationFiles() } else { ModelStore.delete(group) }
                }
                let before = ModelStore.snapshot()
                try await runDownloader(set, policy: policy)
                try Task.checkCancellation()
                ModelStore.recordDownload(for: group, before: before)
                if !group.isSelfVerifying { ModelStore.recordVerification(for: set, group: group) }
                if ModelSet.speakerSets.contains(set) {
                    installedSpeakerSizes[set] = speakerSize(set)
                }
                issues[set] = nil
                onSuccess()
            } catch {
                let failedVerification = error is SpeakerModelLoadFailure || (ModelSet.speakerSets.contains(set) && downloadProgress?.phase == .verifying)
                var issue = Task.isCancelled ? ModelDownloadIssue(kind: .interrupted) : .failure(
                    error, verifying: failedVerification,
                    attempts: automatic ? previous?.attempts ?? 0 : 0, now: Date()
                )
                issue.fromLanguageDetector = set == .onDeviceASR && pendingLanguageDetectionEngine != nil
                issues[set] = issue
                if !automatic && issue.kind != .interrupted {
                    self.error = (error as? AppError) ?? .modelDownloadFailed(error.localizedDescription)
                }
            }
        }
    }

    /// One consumer per operation. Finish and drain before publishing its terminal state.
    private func runDownloader(_ set: ModelSet, policy: LargeTransferPolicy) async throws {
        let (stream, writer) = AsyncStream<ModelDownloadStatus>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let consumer = Task { for await report in stream { downloadProgress = report } }
        do {
            try await downloader(set, policy) { writer.yield($0) }
        } catch {
            writer.finish()
            await consumer.value
            throw error
        }
        writer.finish()
        await consumer.value
    }

    func cancelAndWaitForTransfer() async {
        guard let transfer = activeDownloadTask else { return }
        transfer.cancel()
        await transfer.value
    }

    func cancelDownload() {
        activeDownloadTask?.cancel()
    }
}
