//
//  ModelDownloadConsent.swift
//  Kurn
//
//  Single place that downloads FluidAudio's CoreML models after the user
//  consents in Settings. Each `ModelSet` case only triggers its own model
//  family's download — enabling live transcription never fetches the
//  diarization models, and vice versa.
//

import Foundation
import KurnCore
#if canImport(FluidAudio)
import FluidAudio
#endif

enum ModelSet: Sendable, Hashable, Codable {
    case liveTranscriptionASR
    case onDeviceASR
    case diarization
    case vad
    case fluidAudioASR(FluidAudioASRModel)
    case fluidAudioDiarization(FluidAudioDiarizationModel)
    case fluidAudioUnifiedStreaming
    /// On-device streaming diarizer (FluidAudio Sortformer) for live speaker labels ("本人標記").
    case streamingDiarization
    /// whisper.cpp GGML weights. Carries the variant because, unlike the
    /// FluidAudio sets, the user chooses which weight file to download.
    case whisperCppASR(WhisperCppModel)
    /// sherpa-onnx's diarization model pair (segmentation + speaker embedding
    /// ONNX files). Brings its own downloader, unrelated to FluidAudio's —
    /// same shape as `whisperCppASR`.
    case sherpaOnnxDiarization

    var isInstalled: Bool {
        switch self {
        case .whisperCppASR(let model):
            WhisperCppModelDownloader.isInstalled(model)
        case .sherpaOnnxDiarization:
            SherpaOnnxModelDownloader.isInstalled
        case .liveTranscriptionASR:
            FluidAudioModelAvailability.automaticLive
        case .onDeviceASR:
            FluidAudioModelAvailability.isASRInstalled(.parakeetV3)
        case .diarization:
            FluidAudioModelAvailability.isDiarizationInstalled(.pyannote)
        case .vad:
            ModelStore.isInstalled(.vad)
        case .fluidAudioASR(let model):
            FluidAudioModelAvailability.isASRInstalled(model)
        case .fluidAudioDiarization(let model):
            FluidAudioModelAvailability.isDiarizationInstalled(model)
        case .fluidAudioUnifiedStreaming:
            FluidAudioModelAvailability.isUnifiedStreamingInstalled()
        case .streamingDiarization:
            FluidAudioModelAvailability.isStreamingDiarizationInstalled
        }
    }
}

enum ModelDownloadPhase: Sendable, Equatable {
    case preparing
    case downloading
    case compiling
    case verifying
}

struct ModelDownloadStatus: Sendable, Equatable {
    var fractionCompleted: Double?
    var phase: ModelDownloadPhase

    #if canImport(FluidAudio)
    /// ModelHub assigns half of a repo load to transfer. A subdirectory transfer
    /// (Nemotron) uses the full range, then loads locally without further callbacks.
    static func speakerTransfer(_ report: DownloadProgress, includesCompile: Bool) -> Self {
        switch report.phase {
        case .listing: return .init(fractionCompleted: nil, phase: .preparing)
        case .compiling: return .init(fractionCompleted: nil, phase: .compiling)
        case .downloading:
            if !includesCompile && report.fractionCompleted >= 1 { return .init(fractionCompleted: nil, phase: .compiling) }
            let weight = includesCompile ? 0.5 : 1
            return .scaled(report.fractionCompleted / weight, from: 0, to: 1, phase: .downloading)
        }
    }
    #endif

    /// One step of a download that owns only `lowerBound...upperBound` of the
    /// overall bar (live transcription warms two models, each half of it).
    /// The reported fraction is clamped first, so a library overshooting 1
    /// or reporting a negative value can never move the bar backwards or
    /// past its slice.
    static func scaled(
        _ fraction: Double,
        from lowerBound: Double,
        to upperBound: Double,
        phase: ModelDownloadPhase
    ) -> ModelDownloadStatus {
        let clamped = min(1, max(0, fraction))
        return ModelDownloadStatus(
            fractionCompleted: lowerBound + clamped * (upperBound - lowerBound),
            phase: phase
        )
    }
}

struct ModelDownloadConsent {
    static func validateNetworkIfDownloadNeeded(
        for sets: [ModelSet],
        policy: LargeTransferPolicy,
        network: some NetworkPathSnapshotProviding = NetworkPathObserver.shared,
        isInstalled: @escaping @Sendable (ModelSet) -> Bool = { $0.isInstalled }
    ) throws {
        if sets.contains(where: { !isInstalled($0) }) {
            try policy.validate(network.snapshot)
        }
    }

    static func download(
        _ set: ModelSet,
        policy: LargeTransferPolicy = .wifiOnly,
        network: some NetworkPathSnapshotProviding = NetworkPathObserver.shared,
        isInstalled: @escaping @Sendable (ModelSet) -> Bool = { $0.isInstalled },
        onProgress: @escaping @Sendable (ModelDownloadStatus) -> Void = { _ in }
    ) async throws {
        try policy.validate(network.snapshot)
        try await ResourceGuard.requireModelDownloadHeadroom()
        // Handled before the FluidAudio branch below: whisper.cpp brings its own
        // downloader, so this set must work in a build without FluidAudio linked.
        if case .whisperCppASR(let model) = set {
            try await WhisperCppModelDownloader.download(
                model,
                policy: policy,
                onProgress: onProgress
            )
            try await ResourceGuard.requireModelDownloadHeadroom()
            return
        }
        // Same reasoning as `.whisperCppASR` above: sherpa-onnx brings its own
        // downloader, unrelated to FluidAudio, so this set must also work in a
        // build without FluidAudio linked.
        if case .sherpaOnnxDiarization = set {
            try await SherpaOnnxModelDownloader.download(
                policy: policy,
                onProgress: onProgress
            )
            try await ResourceGuard.requireModelDownloadHeadroom()
            return
        }
        if set.isFluidAudioVariant {
            do {
                try await withResourceReservation(.modelLoading) {
                    try await downloadFluidAudioVariant(set, onProgress: onProgress)
                }
                try await ResourceGuard.requireModelDownloadHeadroom()
            } catch {
                if error is CancellationError { throw error }
                throw SpeakerModelLoadFailure.fromDownload(set, error: error) ?? downloadFailure(for: error, policy: policy, snapshot: network.snapshot)
            }
            return
        }
        #if canImport(FluidAudio)
        try await downloadFluidAudioModels(set, policy: policy, network: network, onProgress: onProgress)
        #else
        throw AppError.modelDownloadRequired(
            NSLocalizedString("settings.fluid_audio.package_missing", comment: "FluidAudio package missing")
        )
        #endif
    }

    /// What a failed FluidAudio download surfaces as: an `AppError` unchanged;
    /// a URL failure the transfer policy explains as `.networkPolicyRestricted`
    /// rather than "offline"; a resource failure (disk full) as itself; and
    /// anything else as `.modelDownloadFailed`. Pure so it is tested without a
    /// real download.
    static func downloadFailure(
        for error: Error,
        policy: LargeTransferPolicy,
        snapshot: NetworkPathSnapshot
    ) -> AppError {
        #if canImport(FluidAudio)
        if case DownloadError.stalled = error { return .networkError(URLError(.timedOut)) }
        if case DownloadError.downloadFailed(_, let underlying) = error {
            return downloadFailure(for: underlying, policy: policy, snapshot: snapshot)
        }
        #endif
        if let appError = error as? AppError { return appError }
        if let restriction = LargeTransferPolicy.restrictionError(for: error, policy: policy, snapshot: snapshot) {
            return restriction
        }
        if let url = error as? URLError { return .networkError(url) }
        if let resource = ResourceGuard.appErrorIfResourceFailure(error) { return resource }
        return .modelDownloadFailed(error.localizedDescription)
    }
}
