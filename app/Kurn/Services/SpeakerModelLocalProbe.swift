import Foundation
import KurnCore
#if canImport(FluidAudio)
import FluidAudio
#endif

enum SpeakerModelLocalProbe {
    static func verify(_ set: ModelSet) async throws {
        #if canImport(FluidAudio)
        try await withResourceReservation(.modelLoading) {
            switch set {
            case .streamingDiarization:
                _ = try FluidAudioDiarizationModelRuntime.makeLocalSortformerDiarizer(timelineConfig: .sortformerDefault)
            case .diarization:
                _ = try await FluidAudioDiarizationModelRuntime.loadPyannoteLocal()
            case .fluidAudioDiarization(.nemotron3):
                _ = try await FluidAudioDiarizationModelRuntime.loadNemotronLocal()
            default: throw AppError.modelDownloadRequired("FluidAudio")
            }
        }
        #else
        throw AppError.modelDownloadRequired(NSLocalizedString("settings.fluid_audio.package_missing", comment: ""))
        #endif
    }
}
