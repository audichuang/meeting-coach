import Foundation
import KurnCore

extension ModelDownloadController {
    func clearDeletedSpeaker(_ group: ModelStore.ModelGroup, settings: AppSettings) {
        guard let set = ModelSet.speakerSets.first(where: { $0.group == group }) else { return }
        issues[set] = nil
        installedSpeakerSizes[set] = nil
        if group == .diarization || group == .streamingDiarization { settings.speakerModelsAutoInstallOff = true }
    }

    func speakerSize(_ set: ModelSet) -> Int64 {
        set == .streamingDiarization ? streamingDiarizationSizeBytes() : postMeetingBytes(set.group)
    }

    func hasSpeakerFiles(_ set: ModelSet) -> Bool {
        switch set {
        case .streamingDiarization: isStreamingDiarizationInstalled()
        case .diarization: isFluidAudioDiarizationInstalled(.pyannote)
        case .fluidAudioDiarization(let model): isFluidAudioDiarizationInstalled(model)
        default: false
        }
    }

    func refreshSpeakerInstallations() {
        #if DEBUG
        guard !debugDownloadStateActive else { return }
        #endif
        for set in ModelSet.speakerSets where downloadingModel != set {
            installedSpeakerSizes[set] = hasSpeakerFiles(set) ? speakerSize(set) : nil
        }
    }

    func status(for set: ModelSet) -> SpeakerModelStatus {
        if downloadingModel == set, let downloadProgress { return SpeakerModelStatus(progress: downloadProgress) }
        if let issue = issues[set] { return issue.status }
        return installedSpeakerSizes[set] == nil ? .notInstalled : .installed
    }

    var streamingDiarizationStatus: SpeakerModelStatus { status(for: .streamingDiarization) }

    var statusModel: ModelSet? {
        if let downloadingModel { return downloadingModel }
        let ordered = issues.keys.sorted { $0.downloadName < $1.downloadName }
        return ordered.first { issues[$0]?.kind != .interrupted } ?? ordered.first
    }

    func statusLine(for set: ModelSet) -> String {
        let status = status(for: set)
        let parts = [set.downloadName, status.label] + (ModelSet.speakerSets.contains(set) && status.canDownload ? [status.actionLabel] : [])
        return parts.joined(separator: " · ")
    }

    // FluidAudio fastV2_1, v3/fp16/Sortformer_v2.1.mlmodelc in diar-streaming-sortformer-coreml.
    static let sortformerDownloadBytes: Int64 = 240_559_362
}
