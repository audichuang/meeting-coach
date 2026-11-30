//
//  ModelDownloadController+StreamingDiarization.swift
//  Kurn
//
//  Download, deletion, and on-disk size refresh for the meeting coach's
//  on-device streaming speaker-tagging model (FluidAudio Sortformer).
//

import Foundation
import KurnCore

extension ModelDownloadController {
    func refreshStreamingDiarizationState() {
        let installed = isStreamingDiarizationInstalled()
        isStreamingDiarizationReady = installed
        streamingDiarizationBytes = installed ? streamingDiarizationSizeBytes() : 0
    }

    /// The live speaker model as the user sees it: Settings, the list card and the recorder hint share this.
    var streamingDiarizationStatus: SpeakerModelStatus {
        SpeakerModelStatus(
            isInstalled: isStreamingDiarizationReady,
            isDownloading: FluidAudioModelPresentation.downloadSection(for: downloadingModel) == .coach,
            fraction: downloadProgress?.fractionCompleted,
            hasFailed: FluidAudioModelPresentation.downloadSection(for: failedModelSet) == .coach
        )
    }

    /// One-tap download from the list card or the recorder hint: the tap is the consent,
    /// so the dialog is skipped; the large-transfer policy still applies inside `download`.
    func downloadStreamingDiarizationNow(settings: AppSettings) {
        guard !isDownloading, !isStreamingDiarizationReady else { return }
        error = nil
        confirmStreamingDiarization(settings: settings)
    }

    func requestStreamingDiarizationDownload() {
        guard !isDownloading, !isStreamingDiarizationReady else { return }
        error = nil
        showingStreamingDiarizationConsent = true
    }

    func confirmStreamingDiarization(settings: AppSettings) {
        showingStreamingDiarizationConsent = false
        download(.streamingDiarization, recordingAs: .streamingDiarization, policy: settings.largeTransferPolicy) { [self] in
            refreshStreamingDiarizationState()
        } cleanup: { [self] in
            refreshStreamingDiarizationState()
        }
    }

    func requestDeleteStreamingDiarization() {
        guard !isDownloading, isStreamingDiarizationReady else { return }
        showingStreamingDiarizationDeleteConfirm = true
    }

    func confirmDeleteStreamingDiarization() {
        showingStreamingDiarizationDeleteConfirm = false
        deleteStreamingDiarizationFiles()
        refreshStreamingDiarizationState()
        refreshInstalledModels()
    }
}
