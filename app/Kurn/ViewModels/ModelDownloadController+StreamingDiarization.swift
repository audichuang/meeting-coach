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
    func requestStreamingDiarizationDownload() {
        guard !isDownloading, !isStreamingDiarizationReady else { return }
        error = nil
        showingStreamingDiarizationConsent = true
    }

    func confirmStreamingDiarization(settings: AppSettings) {
        showingStreamingDiarizationConsent = false
        download(.streamingDiarization, recordingAs: .streamingDiarization, policy: settings.largeTransferPolicy) {}
    }

    func requestDeleteStreamingDiarization() {
        guard !isDownloading, isStreamingDiarizationReady else { return }
        showingStreamingDiarizationDeleteConfirm = true
    }

    func confirmDeleteStreamingDiarization(settings: AppSettings) async {
        showingStreamingDiarizationDeleteConfirm = false
        settings.speakerModelsAutoInstallOff = true
        if downloadingModel == .streamingDiarization { await cancelAndWaitForTransfer() }
        issues[.streamingDiarization] = nil
        deleteStreamingDiarizationFiles()
        refreshSpeakerInstallations()
        refreshInstalledModels()
    }
}
