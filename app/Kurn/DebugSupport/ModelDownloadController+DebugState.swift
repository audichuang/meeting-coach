#if DEBUG
import Foundation
import KurnCore

extension ModelDownloadController {
    var debugDownloadStateActive: Bool {
        ProcessInfo.processInfo.environment["KURN_DEBUG_MODEL_STATUS"] != nil
    }

    func applyDebugDownloadState(
        _ fixture: String? = ProcessInfo.processInfo.environment["KURN_DEBUG_MODEL_STATUS"],
        model: String? = ProcessInfo.processInfo.environment["KURN_DEBUG_STATUS_MODEL"]
    ) {
        guard let fixture else { return }
        let set = debugModelSet(for: model)
        downloadingModel = nil
        downloadProgress = nil
        issues = [:]
        installedSpeakerSizes = [:]
        switch fixture {
        case "ready": installedSpeakerSizes[set] = 240_561_000
        case "interrupted": issues[set] = .init(kind: .interrupted)
        case "failed": issues[set] = .init(kind: .failed)
        case "repair": issues[set] = .init(kind: .repair)
        case "preparing", "downloading", "unknown", "compiling", "verifying":
            downloadingModel = set
            let phase: ModelDownloadPhase = switch fixture {
            case "preparing": .preparing
            case "compiling": .compiling
            case "verifying": .verifying
            default: .downloading
            }
            downloadProgress = .init(fractionCompleted: fixture == "downloading" ? 0.42 : nil, phase: phase)
        default: break
        }
    }
    private func debugModelSet(for model: String?) -> ModelSet {
        switch model {
        case "pyannote": .diarization
        case "nemotron": .fluidAudioDiarization(.nemotron3)
        case "whisper": .whisperCppASR(.base)
        case "asr": (ProcessInfo.processInfo.environment["KURN_DEBUG_TRANSCRIPTION_ASR_MODEL"]
            .flatMap(FluidAudioASRModel.init(rawValue:)) ?? .default).requiredModelSet
        case "live": (ProcessInfo.processInfo.environment["KURN_DEBUG_TRANSCRIPTION_LIVE_MODEL"]
            .flatMap(FluidAudioLiveModel.init(rawValue:)) ?? .default).requiredModelSet
        default: .streamingDiarization
        }
    }
}
#endif
