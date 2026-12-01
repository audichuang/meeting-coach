//
//  ModelDownloadController.swift
//  Kurn
//
//  Owns the FluidAudio model-download machinery that Settings drives: which set
//  is currently downloading, the per-set consent dialogs, the engine choices
//  waiting on a successful download, and the list of what's installed on disk.
//
//  This used to live as a dozen `@State` properties on `SettingsView`, which was
//  fine while Settings was one screen. It no longer is: Transcription, Recording
//  and Storage are separate destinations that all read `downloadingModel` and all
//  can trigger a download, so the state has to outlive any one of them. Settings
//  creates it and puts it in the environment; each screen reads it from there.
//
//  `AppSettings` is passed per call rather than held, so the controller can be
//  constructed without one (a `@State` initializer can't reach the environment).
//

import Foundation
import KurnCore

@MainActor
@Observable
final class ModelDownloadController {

    /// Which FluidAudio model set is currently downloading (`nil` when idle), so
    /// toggles/pickers can't be re-triggered mid-download and the matching
    /// section can surface a progress indicator.
    var downloadingModel: ModelSet?

    /// Byte-level progress and current FluidAudio download phase.
    var downloadProgress: ModelDownloadStatus?

    /// Downloaded model entries, refreshed when Storage appears and after any
    /// download or deletion.
    var installedModels: [ModelStore.InstalledModel] = []

    /// Model entry awaiting a delete confirmation, if any.
    var pendingModelDeletion: ModelStore.InstalledModel?

    /// Surfaced only if a consented download actually fails — the consent flags
    /// themselves are set after success, so a failure leaves the feature off and
    /// the consent dialog available to retry.
    var error: AppError?
    var completedTransfers = 0
    var alertOwner: UUID?
    var issues: [ModelSet: ModelDownloadIssue] {
        didSet {
            if let data = try? JSONEncoder().encode(issues) { historyDefaults?.set(data, forKey: Self.historyKey) }
        }
    }
    private static let historyKey = "settings.modelDownloadIssues"
    private let historyDefaults: UserDefaults?
    let postMeetingBytes: (ModelStore.ModelGroup) -> Int64
    let verificationState: (ModelStore.ModelGroup, Int64) -> ModelVerificationState
    let localProbe: @Sendable (ModelSet) async throws -> Void
    var verifiedSpeakerSizes: [ModelSet: Int64] = [:]

    // MARK: - Consent dialogs

    var showingASRConsent = false
    var showingBatchASRConsent = false
    var showingDiarizationConsent = false
    var showingSherpaOnnxConsent = false
    var showingVADConsent = false
    var showingWhisperCppConsent = false
    var showingFluidAudioModelConsent = false
    var showingStreamingDiarizationConsent = false
    var showingStreamingDiarizationDeleteConfirm = false
    var isStreamingDiarizationReady: Bool { streamingDiarizationStatus == .installed }
    var streamingDiarizationBytes: Int64 { verifiedSpeakerSizes[.streamingDiarization] ?? 0 }
    var pendingFluidAudioSelection: FluidAudioModelSelection?

    /// Variant chooser shown when whisper.cpp is picked and its weights aren't on
    /// disk yet. This is a separate presentation from `showingWhisperCppConsent`
    /// because the engine picker can't offer a size — the size picker only makes
    /// sense once the engine is the selected one, which is *after* the download.
    /// The chooser breaks that circle: the user picks the size and consents in
    /// the same step.
    var showingWhisperCppModelChoice = false

    // MARK: - Choices awaiting a download

    /// Engine choices awaiting a successful on-device-ASR model download before
    /// they're applied (both the transcription and language-detection pickers
    /// can require that model).
    var pendingTranscriptionEngine: TranscriptionEngine?
    var pendingLanguageDetectionEngine: LanguageDetectionEngine?
    var pendingDiarizationEngine: DiarizationEngine?
    var pendingVADEngine: VADEngine?

    /// whisper.cpp weight file awaiting its download. Set both when the engine
    /// itself is picked (using the currently selected variant) and when the user
    /// switches variants, since either can require a fetch.
    var pendingWhisperCppModel: WhisperCppModel?

    /// True while any set is downloading. Controls across every Settings screen
    /// disable on this so two screens can't start competing downloads.
    var isDownloading: Bool { downloadingModel != nil }

    /// The in-flight download, so it can be cancelled (H7 PR 15). Not stored
    /// as part of `download(...)`'s local scope because cancellation has to
    /// be reachable from outside that function, by whichever screen is
    /// showing `downloadProgress`.
    var activeDownloadTask: Task<Void, Never>?

    /// Performs one consented download and reports progress. Production is
    /// `ModelDownloadConsent.download` (network policy, headroom, the real
    /// FluidAudio/whisper.cpp/sherpa-onnx downloaders); tests inject a script.
    typealias Downloader = @Sendable (
        ModelSet,
        LargeTransferPolicy,
        @escaping @Sendable (ModelDownloadStatus) -> Void
    ) async throws -> Void

    let downloader: Downloader
    private let isWhisperCppInstalled: (WhisperCppModel) -> Bool
    let isFluidAudioASRInstalled: (FluidAudioASRModel) -> Bool
    let isFluidAudioDiarizationInstalled: (FluidAudioDiarizationModel) -> Bool
    let isFluidAudioUnifiedStreamingInstalled: () -> Bool
    let isAutomaticFluidAudioLiveInstalled: () -> Bool
    let isStreamingDiarizationInstalled: () -> Bool
    let streamingDiarizationSizeBytes: () -> Int64
    let deleteStreamingDiarizationFiles: () -> Void
    let networkPath: any NetworkPathSnapshotProviding
    init(
        historyDefaults: UserDefaults? = nil,
        postMeetingBytes: @escaping (ModelStore.ModelGroup) -> Int64 = { ModelStore.sizeOnDisk($0) },
        verificationState: @escaping (ModelStore.ModelGroup, Int64) -> ModelVerificationState = {
            ModelVerification.state(id: ModelVerification.recordID(for: $0), currentSize: $1)
        },
        localProbe: @escaping @Sendable (ModelSet) async throws -> Void = SpeakerModelLocalProbe.verify,
        downloader: @escaping Downloader = { set, policy, onProgress in
            try await ModelDownloadConsent.download(set, policy: policy, onProgress: onProgress)
        },
        isWhisperCppInstalled: @escaping (WhisperCppModel) -> Bool = WhisperCppModelDownloader.isInstalled,
        isFluidAudioASRInstalled: @escaping (FluidAudioASRModel) -> Bool = FluidAudioModelAvailability.isASRInstalled,
        isFluidAudioDiarizationInstalled: @escaping (FluidAudioDiarizationModel) -> Bool = FluidAudioModelAvailability.hasDiarizationFiles,
        isFluidAudioUnifiedStreamingInstalled: @escaping () -> Bool = FluidAudioModelAvailability.isUnifiedStreamingInstalled,
        isAutomaticFluidAudioLiveInstalled: @escaping () -> Bool = { FluidAudioModelAvailability.automaticLive },
        isStreamingDiarizationInstalled: @escaping () -> Bool = { FluidAudioModelAvailability.hasStreamingDiarizationFiles },
        streamingDiarizationSizeBytes: @escaping () -> Int64 = { ModelStore.sizeOnDisk(.streamingDiarization) },
        deleteStreamingDiarizationFiles: @escaping () -> Void = { ModelStore.delete(.streamingDiarization) },
        networkPath: any NetworkPathSnapshotProviding = NetworkPathObserver.shared
    ) {
        #if DEBUG
        self.historyDefaults = ProcessInfo.processInfo.environment["KURN_DEBUG_MODEL_STATUS"] == nil ? historyDefaults : nil
        #else
        self.historyDefaults = historyDefaults
        #endif
        self.issues = historyDefaults?.data(forKey: Self.historyKey).flatMap {
            try? JSONDecoder().decode([ModelSet: ModelDownloadIssue].self, from: $0)
        } ?? [:]
        self.postMeetingBytes = postMeetingBytes
        self.verificationState = verificationState
        self.localProbe = localProbe
        self.networkPath = networkPath
        self.downloader = downloader
        self.isWhisperCppInstalled = isWhisperCppInstalled
        self.isFluidAudioASRInstalled = isFluidAudioASRInstalled
        self.isFluidAudioDiarizationInstalled = isFluidAudioDiarizationInstalled
        self.isFluidAudioUnifiedStreamingInstalled = isFluidAudioUnifiedStreamingInstalled
        self.isAutomaticFluidAudioLiveInstalled = isAutomaticFluidAudioLiveInstalled
        self.isStreamingDiarizationInstalled = isStreamingDiarizationInstalled
        self.streamingDiarizationSizeBytes = streamingDiarizationSizeBytes
        self.deleteStreamingDiarizationFiles = deleteStreamingDiarizationFiles
        refreshSpeakerVerification()
        #if DEBUG
        applyDebugDownloadState()
        #endif
    }

    // MARK: - Engine selection (consent gates)

    /// Apply a transcription-engine choice, intercepting the FluidAudio engine
    /// to trigger a one-time model download (and deferring the change until it
    /// succeeds). Whisper without a configured provider is ignored (the row is
    /// disabled); `transcriptionProviders` is passed in because it depends on
    /// Keychain state the view tracks via its key revision.
    func selectTranscriptionEngine(
        _ engine: TranscriptionEngine,
        settings: AppSettings,
        transcriptionProviders: [AIProvider]
    ) {
        guard !isDownloading else { return }
        if interceptFluidAudioTranscription(engine, settings: settings) { return }
        if engine == .whisperAPI {
            guard let first = transcriptionProviders.first else { return }
            // Point the transcription provider at a configured, capable provider
            // if the stored one is no longer valid.
            if !transcriptionProviders.contains(where: { $0.id == settings.transcriptionProviderID }) {
                settings.transcriptionProviderID = first.id
            }
        }
        let required = engine.requiredModelSet(
            whisperCppModel: settings.whisperCppModel,
            fluidAudioASRModel: settings.fluidAudioASRModel
        )
        switch required {
        case .whisperCppASR(let model) where needsWhisperCppDownload(model):
            // Don't commit to a size here — let the chooser offer all of them.
            pendingTranscriptionEngine = engine
            showingWhisperCppModelChoice = true
        default:
            settings.transcriptionEngine = engine
        }
    }

    /// Apply a whisper.cpp variant choice from the size picker, downloading its
    /// weights first when they aren't on disk yet.
    func selectWhisperCppModel(_ model: WhisperCppModel, settings: AppSettings) {
        if needsWhisperCppDownload(model) {
            pendingWhisperCppModel = model
            showingWhisperCppConsent = true
        } else {
            settings.whisperCppModel = model
        }
    }

    /// A size picked in the first-run chooser. Downloading it is the consent, so
    /// an already-installed variant is applied immediately with no second prompt.
    func chooseWhisperCppModel(_ model: WhisperCppModel, settings: AppSettings) {
        guard needsWhisperCppDownload(model) else {
            settings.whisperCppModel = model
            if let engine = pendingTranscriptionEngine {
                settings.transcriptionEngine = engine
            }
            pendingTranscriptionEngine = nil
            return
        }
        pendingWhisperCppModel = model
        confirmWhisperCpp(settings: settings)
    }

    /// Keyed on the file rather than on `whisperCppModelsConsented`, because
    /// each variant is a separate download and Storage lets the user delete one
    /// while keeping another — the consent flag can't express that.
    private func needsWhisperCppDownload(_ model: WhisperCppModel) -> Bool {
        !isWhisperCppInstalled(model)
    }

    /// Apply a language-detection choice, intercepting the FluidAudio detector
    /// to trigger the same one-time on-device-ASR model download.
    func selectLanguageDetectionEngine(_ engine: LanguageDetectionEngine, settings: AppSettings) {
        guard !isDownloading else { return }
        if engine.requiredModelSet == .onDeviceASR &&
            (!settings.fluidAudioBatchASRModelsConsented || !isFluidAudioASRInstalled(.parakeetV3)) {
            pendingLanguageDetectionEngine = engine
            showingBatchASRConsent = true
        } else {
            settings.languageDetectionEngine = engine
        }
    }

    func selectDiarizationEngine(_ engine: DiarizationEngine, settings: AppSettings) {
        guard !isDownloading else { return }
        if interceptFluidAudioDiarization(engine, settings: settings) { return }
        if engine == .sherpaOnnx && !settings.sherpaOnnxModelsConsented {
            pendingDiarizationEngine = engine
            showingSherpaOnnxConsent = true
        } else {
            settings.diarizationEngine = engine
        }
    }

    /// Apply a VAD choice, intercepting the FluidAudio engine to trigger the
    /// one-time Silero VAD model download.
    func selectVADEngine(_ engine: VADEngine, settings: AppSettings) {
        if engine.requiredModelSet == .vad && !settings.fluidAudioVADModelsConsented {
            pendingVADEngine = engine
            showingVADConsent = true
        } else {
            settings.vadEngine = engine
        }
    }

    func setLiveTranscriptionEnabled(_ enabled: Bool, settings: AppSettings) {
        guard !isDownloading else { return }
        if interceptFluidAudioLive(enabled, settings: settings) { return }
        settings.liveTranscriptionEnabled = enabled
    }

    // MARK: - Confirmed downloads

    func confirmLiveTranscriptionASR(settings: AppSettings) {
        download(.liveTranscriptionASR, recordingAs: .liveTranscription, policy: settings.largeTransferPolicy) { [self] in
            settings.fluidAudioASRModelsConsented = true
            if !applyPendingDefaultFluidAudioSelection(for: .liveTranscriptionASR, settings: settings) {
                settings.liveTranscriptionEnabled = true
            }
        } cleanup: { [self] in
            clearPendingFluidAudioSelection(for: .liveTranscriptionASR)
        }
    }

    func confirmBatchASR(settings: AppSettings) {
        download(.onDeviceASR, recordingAs: .onDeviceLanguage, policy: settings.largeTransferPolicy) { [self] in
            guard validatePendingFluidAudioSelection(for: .onDeviceASR, settings: settings) else { return }
            settings.fluidAudioBatchASRModelsConsented = true
            _ = applyPendingDefaultFluidAudioSelection(for: .onDeviceASR, settings: settings)
            // Apply whichever picker requested the download.
            if let engine = pendingTranscriptionEngine {
                settings.transcriptionEngine = engine
            }
            if let engine = pendingLanguageDetectionEngine {
                settings.languageDetectionEngine = engine
            }
        } cleanup: { [self] in
            pendingTranscriptionEngine = nil
            pendingLanguageDetectionEngine = nil
            clearPendingFluidAudioSelection(for: .onDeviceASR)
        }
    }

    func cancelBatchASR() {
        pendingTranscriptionEngine = nil
        pendingLanguageDetectionEngine = nil
        clearPendingFluidAudioSelection(for: .onDeviceASR)
    }

    func confirmDiarization(settings: AppSettings) {
        guard let engine = pendingDiarizationEngine else { return }
        pendingDiarizationEngine = nil
        download(.diarization, recordingAs: .diarization, policy: settings.largeTransferPolicy) { [self] in
            settings.fluidAudioDiarizationModelsConsented = true
            _ = applyPendingDefaultFluidAudioSelection(for: .diarization, settings: settings)
            settings.diarizationEngine = engine
        } cleanup: { [self] in
            clearPendingFluidAudioSelection(for: .diarization)
        }
    }

    func cancelDiarization() {
        pendingDiarizationEngine = nil
        clearPendingFluidAudioSelection(for: .diarization)
    }

    func confirmSherpaOnnx(settings: AppSettings) {
        guard let engine = pendingDiarizationEngine else { return }
        pendingDiarizationEngine = nil
        download(.sherpaOnnxDiarization, recordingAs: .sherpaOnnxDiarization, policy: settings.largeTransferPolicy) {
            settings.sherpaOnnxModelsConsented = true
            settings.diarizationEngine = engine
        }
    }

    func cancelSherpaOnnx() {
        pendingDiarizationEngine = nil
    }

    func confirmVAD(settings: AppSettings) {
        guard let engine = pendingVADEngine else { return }
        pendingVADEngine = nil
        download(.vad, recordingAs: .vad, policy: settings.largeTransferPolicy) {
            settings.fluidAudioVADModelsConsented = true
            settings.vadEngine = engine
        }
    }

    func cancelVAD() {
        pendingVADEngine = nil
    }

    func confirmWhisperCpp(settings: AppSettings) {
        guard let model = pendingWhisperCppModel else { return }
        download(.whisperCppASR(model), recordingAs: .whisperCpp, policy: settings.largeTransferPolicy) { [self] in
            settings.whisperCppModelsConsented = true
            settings.whisperCppModel = model
            // Set only when the engine picker (rather than the variant picker)
            // started this download.
            if let engine = pendingTranscriptionEngine {
                settings.transcriptionEngine = engine
            }
        } cleanup: { [self] in
            pendingTranscriptionEngine = nil
            pendingWhisperCppModel = nil
        }
    }

    func cancelWhisperCpp() {
        pendingTranscriptionEngine = nil
        pendingWhisperCppModel = nil
    }

    // MARK: - Installed models

    /// Recompute installed model entries off the main thread.
    func refreshInstalledModels() {
        Task { @MainActor in
            installedModels = await Task.detached {
                ModelStore.installedModels()
            }.value
        }
    }

    /// Delete a model entry from disk and turn off any feature that uses it so
    /// the UI reflects the removal and it can be re-downloaded later.
    func deleteModel(_ model: ModelStore.InstalledModel, settings: AppSettings) {
        ModelStore.delete(model)
        guard let group = model.group else {
            pendingModelDeletion = nil
            refreshInstalledModels()
            return
        }
        clearDeletedSpeaker(group, settings: settings)
        switch group {
        case .liveTranscription:
            disableDeletedLegacyFluidAudioLive(settings: settings)
            settings.fluidAudioASRModelsConsented = false
        case .onDeviceLanguage:
            settings.fluidAudioBatchASRModelsConsented = false
            // Turn off the engines that depend on the multilingual on-device
            // model so the UI doesn't point at a now-missing model.
            if settings.transcriptionEngine == .fluidAudioParakeet && settings.fluidAudioASRModel == .parakeetV3 {
                settings.transcriptionEngine = .appleSpeech
            }
            if settings.languageDetectionEngine == .fluidAudioLID {
                settings.languageDetectionEngine = .byTranscriber
            }
        case .diarization:
            settings.fluidAudioDiarizationModelsConsented = false
            disableDeletedLegacyFluidAudioDiarization(settings: settings)
        case .fluidAudioASR, .nemotronDiarization:
            handleDeletedFluidAudioVariant(model, settings: settings)
        case .streamingDiarization:
            refreshSpeakerVerification()
        case .sherpaOnnxDiarization:
            settings.sherpaOnnxModelsConsented = false
            if settings.diarizationEngine == .sherpaOnnx {
                settings.diarizationEngine = .heuristic
            }
        case .vad:
            settings.fluidAudioVADModelsConsented = false
            settings.vadEngine = .energyThreshold
        case .whisperCpp:
            // Variants are listed and deleted one at a time, so only tear the
            // engine down once the last set of weights is gone.
            let remaining = WhisperCppModel.allCases.filter(isWhisperCppInstalled)
            if remaining.isEmpty {
                settings.whisperCppModelsConsented = false
                if settings.transcriptionEngine == .whisperCpp {
                    settings.transcriptionEngine = .appleSpeech
                }
            } else if !remaining.contains(settings.whisperCppModel) {
                // The active variant was the one deleted; point at one that is
                // still installed rather than leaving the engine with no weights.
                settings.whisperCppModel = remaining[0]
            }
        }
        pendingModelDeletion = nil
        refreshInstalledModels()
    }
}
