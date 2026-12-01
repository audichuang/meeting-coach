import KurnCore
import SwiftUI

private struct FluidAudioSelectedModelDownloadButton: View {
    let isInstalled: Bool
    let isSelectionEnabled: Bool
    var isActive = false
    var location: FluidAudioModelPresentation.SelectedModelLocation = .standalone
    var statusLine: String?
    let action: () -> Void

    var body: some View {
        let state = FluidAudioModelPresentation.downloadActionState(
            isInstalled: isInstalled,
            isSelectionEnabled: isSelectionEnabled,
            isActive: isActive,
            location: location
        )
        if state.isVisible {
            if let statusLine {
                Text(verbatim: statusLine)
            }
            Button(NSLocalizedString("settings.fluid_audio.download_selected", comment: ""), action: action)
                .disabled(!state.isEnabled)
        }
    }
}

struct FluidAudioASRSettingsControls: View {
    @Environment(AppSettings.self) private var settings
    let downloadAlertOwner: UUID
    @Environment(ModelDownloadController.self) private var downloads
    var location: FluidAudioModelPresentation.SelectedModelLocation = .advanced

    private func asrModelOption(_ model: FluidAudioASRModel) -> some View {
        Text(verbatim: FluidAudioModelPresentation.modelLabel(name: model.displayName, approximateBytes: model.approximateBytes))
            .tag(model)
            .disabled(!FluidAudioModelPresentation.canSelectASRModel(
                model,
                language: settings.defaultLanguage,
                isDownloading: downloads.isDownloading
            ))
    }

    private var modelPicker: some View {
        Picker(
            NSLocalizedString("settings.fluid_audio.asr_model", comment: ""),
            selection: Binding(
                get: { settings.fluidAudioASRModel },
                set: {
                    downloads.claimAlerts(for: downloadAlertOwner)
                    downloads.selectFluidAudioASRModel($0, settings: settings)
                }
            )
        ) {
            let groups = ASRModelGrouping.split(FluidAudioASRModel.allCases, language: settings.defaultLanguage)
            ForEach(groups.supported) { asrModelOption($0) }
            if !groups.unsupported.isEmpty {
                // Kept listed (not dropped) so a saved selection stays visible.
                Section(String(
                    format: NSLocalizedString("settings.fluid_audio.unsupported_group", comment: "Heading for models that do not support the language"),
                    settings.defaultLanguage.displayName
                )) {
                    ForEach(groups.unsupported) { asrModelOption($0) }
                }
            }
        }
        .accessibilityIdentifier("settings.fluid_audio.asr_model")
        .disabled(downloads.isDownloading)
    }

    var body: some View {
        let model = settings.fluidAudioASRModel
        let installed = downloads.isFluidAudioASRInstalled(model)
        let supported = model.supports(settings.defaultLanguage)
        if location != .primary {
            modelPicker
        } else if installed && !supported {
            LabeledContent(
                NSLocalizedString("settings.fluid_audio.asr_model", comment: ""),
                value: model.displayName
            )
        }
        FluidAudioSelectedModelDownloadButton(
            isInstalled: installed,
            isSelectionEnabled: FluidAudioModelPresentation.canSelectASRModel(
                settings.fluidAudioASRModel,
                language: settings.defaultLanguage,
                isDownloading: downloads.isDownloading
            ),
            isActive: settings.transcriptionEngine == .fluidAudioParakeet,
            location: location,
            statusLine: location == .primary ? "\(model.displayName) · \(downloads.status(for: model.requiredModelSet).label)" : nil,
            action: {
                downloads.claimAlerts(for: downloadAlertOwner)
                downloads.selectFluidAudioASRModel(settings.fluidAudioASRModel, settings: settings)
            }
        )
        if location != .primary {
            Text(NSLocalizedString("settings.fluid_audio.asr_english_only", comment: ""))
                .font(.footnote)
                .foregroundStyle(.secondary)
            Text(NSLocalizedString("settings.fluid_audio.asr_language_footer", comment: ""))
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        if !supported {
            Text(NSLocalizedString("settings.fluid_audio.asr_language_unavailable", comment: ""))
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }
}

struct FluidAudioDiarizationSettingsControls: View {
    @Environment(AppSettings.self) private var settings
    let downloadAlertOwner: UUID
    @Environment(ModelDownloadController.self) private var downloads

    var body: some View {
        Picker(
            NSLocalizedString("settings.fluid_audio.diarization_model", comment: ""),
            selection: Binding(
                get: { settings.fluidAudioDiarizationModel },
                set: {
                    downloads.claimAlerts(for: downloadAlertOwner)
                    downloads.selectFluidAudioDiarizationModel($0, settings: settings)
                }
            )
        ) {
            ForEach(FluidAudioDiarizationModel.allCases) { model in
                Text(verbatim: FluidAudioModelPresentation.modelLabel(name: model.displayName, approximateBytes: model.approximateBytes))
                    .tag(model)
            }
        }
        .accessibilityIdentifier("settings.fluid_audio.diarization_model")
        .disabled(downloads.isDownloading)
        FluidAudioSelectedModelDownloadButton(
            isInstalled: downloads.status(for: settings.fluidAudioDiarizationModel.requiredModelSet) == .installed,
            isSelectionEnabled: !downloads.isDownloading,
            action: {
                downloads.claimAlerts(for: downloadAlertOwner)
                downloads.selectFluidAudioDiarizationModel(settings.fluidAudioDiarizationModel, settings: settings)
            }
        )
        if settings.fluidAudioDiarizationModel == .pyannote {
            Picker(
                NSLocalizedString("settings.fluid_audio.segmentation_batch", comment: ""),
                selection: Binding(
                    get: { settings.fluidAudioSegmentationBatchSize },
                    set: { settings.fluidAudioSegmentationBatchSize = $0 }
                )
            ) {
                ForEach(FluidAudioSegmentationBatchSize.allCases) { batchSize in
                    Text(verbatim: FluidAudioModelPresentation.batchSizeLabel(batchSize)).tag(batchSize)
                }
            }
            .accessibilityIdentifier("settings.fluid_audio.segmentation_batch")
            .disabled(downloads.isDownloading)
            Text(NSLocalizedString("settings.fluid_audio.segmentation_batch_footer", comment: ""))
                .font(.footnote)
                .foregroundStyle(.secondary)
        } else {
            Text(NSLocalizedString("settings.fluid_audio.nemotron_diarization_footer", comment: ""))
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }
}

struct FluidAudioLiveSettingsControls: View {
    @Environment(AppSettings.self) private var settings
    let downloadAlertOwner: UUID
    @Environment(ModelDownloadController.self) private var downloads
    var location: FluidAudioModelPresentation.SelectedModelLocation = .standalone

    private var modelPicker: some View {
        Picker(
            NSLocalizedString("settings.fluid_audio.live_model", comment: ""),
            selection: Binding(
                get: { settings.fluidAudioLiveModel },
                set: {
                    downloads.claimAlerts(for: downloadAlertOwner)
                    downloads.selectFluidAudioLiveModel($0, settings: settings)
                }
            )
        ) {
            ForEach(FluidAudioLiveModel.allCases) { model in
                Text(verbatim: FluidAudioModelPresentation.liveModelLabel(model))
                    .tag(model)
                    .disabled(!FluidAudioModelPresentation.canSelectLiveModel(
                        model,
                        language: settings.defaultLanguage,
                        isDownloading: downloads.isDownloading
                    ))
            }
        }
        .accessibilityIdentifier("settings.fluid_audio.live_model")
        .disabled(downloads.isDownloading)
    }

    var body: some View {
        let model = settings.fluidAudioLiveModel
        let installed = FluidAudioModelPresentation.isLiveModelInstalled(
            model,
            automaticInstalled: downloads.isAutomaticFluidAudioLiveInstalled,
            unifiedInstalled: downloads.isFluidAudioUnifiedStreamingInstalled
        )
        let guidance = FluidAudioModelPresentation.liveLanguageGuidance(
            location == .primary ? model : .nemotronUnified,
            language: settings.defaultLanguage
        )
        if location != .primary {
            modelPicker
        } else if guidance != nil && (installed || !settings.liveTranscriptionEnabled) {
            LabeledContent(
                NSLocalizedString("settings.fluid_audio.live_model", comment: ""),
                value: model.displayName
            )
        }
        FluidAudioSelectedModelDownloadButton(
            isInstalled: installed,
            isSelectionEnabled: FluidAudioModelPresentation.canSelectLiveModel(
                settings.fluidAudioLiveModel,
                language: settings.defaultLanguage,
                isDownloading: downloads.isDownloading
            ),
            isActive: settings.liveTranscriptionEnabled,
            location: location,
            statusLine: location == .primary ? "\(model.displayName) · \(downloads.status(for: model.requiredModelSet).label)" : nil,
            action: {
                downloads.claimAlerts(for: downloadAlertOwner)
                downloads.selectFluidAudioLiveModel(settings.fluidAudioLiveModel, settings: settings)
            }
        )
        if let guidance {
            Text(verbatim: guidance)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        if location != .primary {
            Text(NSLocalizedString("settings.fluid_audio.live_model_footer", comment: ""))
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }
}
