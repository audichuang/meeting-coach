#if DEBUG
import Foundation

extension ModelDownloadController {
    var debugDownloadStateActive: Bool {
        ProcessInfo.processInfo.environment["KURN_DEBUG_MODEL_STATUS"] != nil
    }

    func applyDebugDownloadState(
        _ fixture: String? = ProcessInfo.processInfo.environment["KURN_DEBUG_MODEL_STATUS"],
        model: String? = ProcessInfo.processInfo.environment["KURN_DEBUG_STATUS_MODEL"]
    ) {
        guard let fixture else { return }
        let set: ModelSet = switch model {
        case "pyannote": .diarization
        case "nemotron": .fluidAudioDiarization(.nemotron3)
        case "whisper": .whisperCppASR(.base)
        default: .streamingDiarization
        }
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
}
#endif
