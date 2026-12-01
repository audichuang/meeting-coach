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
        let verifying = ModelSet.speakerSets.contains(set) && previous?.kind != .repair
            && verifiedSpeakerSizes[set] == nil && hasSpeakerFiles(set)
        downloadingModel = set
        // If the process exits before the operation commits, offer an explicit resume next launch.
        issues[set] = ModelDownloadIssue(kind: .interrupted)
        downloadProgress = ModelDownloadStatus(fractionCompleted: 0, phase: verifying ? .verifying : .preparing)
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
                if verifying {
                    try await localProbe(set)
                } else {
                    if previous?.kind == .repair {
                        if set == .streamingDiarization { deleteStreamingDiarizationFiles() } else { ModelStore.delete(group) }
                    }
                    let before = ModelStore.snapshot()
                    try await runDownloader(set, policy: policy)
                    ModelStore.recordDownload(for: group, before: before)
                }
                try Task.checkCancellation()
                if !group.isSelfVerifying { ModelStore.recordVerification(for: set, group: group) }
                if ModelSet.speakerSets.contains(set) {
                    verifiedSpeakerSizes[set] = speakerSize(set)
                }
                issues[set] = nil
                onSuccess()
            } catch {
                let loadingSpeaker = ModelSet.speakerSets.contains(set) && downloadProgress?.phase == .compiling
                let issue = ModelDownloadIssue.failure(
                    Task.isCancelled ? CancellationError() : error, verifying: verifying || loadingSpeaker,
                    attempts: automatic ? previous?.attempts ?? 0 : 0, now: Date()
                )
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

    func cancelDownload() {
        activeDownloadTask?.cancel()
    }
}
