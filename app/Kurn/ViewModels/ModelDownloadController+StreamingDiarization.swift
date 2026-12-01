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

    func confirmDeleteStreamingDiarization(settings: AppSettings) {
        showingStreamingDiarizationDeleteConfirm = false
        settings.speakerModelsAutoInstallOff = true
        deleteStreamingDiarizationFiles()
        refreshStreamingDiarizationState()
        refreshInstalledModels()
    }
}
