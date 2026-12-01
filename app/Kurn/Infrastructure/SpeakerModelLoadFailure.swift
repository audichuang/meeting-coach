import CoreML
import Foundation
import KurnCore
#if canImport(FluidAudio)
import FluidAudio
#endif

/// Sent by runtime loaders, which outlive the settings screen and cannot depend on its controller.
struct SpeakerModelLoadFailure: NotificationCenter.MainActorMessage, LocalizedError {
    typealias Subject = NSObject
    let set: ModelSet
    let reason: String
    var errorDescription: String? { reason }

    @MainActor
    static func report(_ set: ModelSet, error: Error) {
        guard !Task.isCancelled, !(error is CancellationError) else { return }
        if case AppError.modelDownloadRequired = error { return }
        NotificationCenter.default.post(Self(set: set, reason: error.localizedDescription))
    }

    /// FluidAudio's download-and-load already verifies the model. Preserve a
    /// loader error across its download-error translation without loading twice.
    static func fromDownload(_ set: ModelSet, error: Error) -> Self? {
        guard ModelSet.speakerSets.contains(set) else { return nil }
        #if canImport(FluidAudio)
        switch error {
        case SortformerError.modelLoadFailed, Nemotron3Error.modelLoadFailed, OfflineDiarizationError.modelNotLoaded:
            return Self(set: set, reason: error.localizedDescription)
        default: break
        }
        #endif
        guard (error as NSError).domain == MLModelError.errorDomain else { return nil }
        return Self(set: set, reason: error.localizedDescription)
    }
}
