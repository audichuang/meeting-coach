import Foundation
import KurnCore

extension ModelSet {
    static let speakerSets: [Self] = [.streamingDiarization, .diarization, .fluidAudioDiarization(.nemotron3)]

    var group: ModelStore.ModelGroup {
        switch self {
        case .liveTranscriptionASR: .liveTranscription
        case .onDeviceASR: .onDeviceLanguage
        case .diarization: .diarization
        case .vad: .vad
        case .fluidAudioASR, .fluidAudioUnifiedStreaming: .fluidAudioASR
        case .fluidAudioDiarization: .nemotronDiarization
        case .streamingDiarization: .streamingDiarization
        case .whisperCppASR: .whisperCpp
        case .sherpaOnnxDiarization: .sherpaOnnxDiarization
        }
    }

    var downloadName: String {
        switch self {
        case .streamingDiarization: "Sortformer"
        case .diarization: FluidAudioDiarizationModel.pyannote.displayName
        case .fluidAudioASR(let model): model.displayName
        case .fluidAudioDiarization(let model): model.displayName
        case .whisperCppASR(let model): "Whisper · " + model.displayName
        case .fluidAudioUnifiedStreaming: FluidAudioASRModel.nemotronUnified.displayName
        default: group.displayName
        }
    }
}
