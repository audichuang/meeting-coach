import Foundation
import KurnCore

enum FluidAudioModelAvailability {
    static var automaticLive: Bool {
        #if canImport(FluidAudio)
        FluidAudioAutomaticStreamingRuntime.isInstalled
        #else
        false
        #endif
    }

    static func isASRInstalled(_ model: FluidAudioASRModel) -> Bool {
        #if canImport(FluidAudio)
        FluidAudioASRModelRuntime.isInstalled(model)
        #else
        false
        #endif
    }

    static func hasDiarizationFiles(_ model: FluidAudioDiarizationModel) -> Bool {
        #if canImport(FluidAudio)
        FluidAudioDiarizationModelRuntime.isInstalled(model)
        #else
        false
        #endif
    }

    static var hasStreamingDiarizationFiles: Bool {
        #if canImport(FluidAudio)
        FluidAudioDiarizationModelRuntime.isSortformerInstalled
        #else
        false
        #endif
    }

    static func isDiarizationInstalled(_ model: FluidAudioDiarizationModel) -> Bool {
        hasDiarizationFiles(model) && verified(model.requiredModelSet.group)
    }

    static var isStreamingDiarizationInstalled: Bool {
        hasStreamingDiarizationFiles && verified(.streamingDiarization)
    }

    private static func verified(_ group: ModelStore.ModelGroup) -> Bool {
        let bytes = ModelStore.sizeOnDisk(group)
        guard bytes > 0, case .verified = ModelVerification.state(id: group.rawValue, currentSize: bytes) else { return false }
        return true
    }

    static func isUnifiedStreamingInstalled() -> Bool {
        #if canImport(FluidAudio)
        FluidAudioASRModelRuntime.isUnifiedStreamingInstalled
        #else
        false
        #endif
    }
}
