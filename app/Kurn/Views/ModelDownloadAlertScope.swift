import KurnCore
import SwiftUI

extension ModelDownloadController {
    /// One screen can stay mounted underneath another (or beside it on iPad).
    /// Dismissing an inactive presenter's binding must not consume the active presenter's alert.
    func alertBinding<Value>(
        _ key: ReferenceWritableKeyPath<ModelDownloadController, Value>, owner: UUID, hidden: Value
    ) -> Binding<Value> {
        Binding(get: { self.alertOwner == owner ? self[keyPath: key] : hidden },
                set: { if self.alertOwner == owner { self[keyPath: key] = $0 } })
    }
}

// MARK: - Model download consent dialogs

/// Consent dialogs shown before the first FluidAudio model download for a given
/// feature, plus the failure alert. Every Settings screen that can start a
/// download attaches this, so the dialog follows whichever screen triggered it.
struct ModelDownloadAlerts: ViewModifier {
    let owner: UUID
    @Bindable var downloads: ModelDownloadController
    let settings: AppSettings
    /// Offered on a download the large-transfer policy refused. `nil` on the
    /// Transcription screen, where the switches are already on screen.
    var onOpenNetworkSettings: (() -> Void)?

    func body(content: Content) -> some View {
        content
            .modelDownloadDialog(
                isPresented: downloads.alertBinding(\.showingASRConsent, owner: owner, hidden: false),
                onConfirm: { downloads.confirmLiveTranscriptionASR(settings: settings) },
                onCancel: { downloads.clearPendingFluidAudioSelection(for: .liveTranscriptionASR) }
            )
            .modelDownloadDialog(
                isPresented: downloads.alertBinding(\.showingBatchASRConsent, owner: owner, hidden: false),
                onConfirm: { downloads.confirmBatchASR(settings: settings) },
                onCancel: { downloads.cancelBatchASR() }
            )
            .modelDownloadDialog(
                isPresented: downloads.alertBinding(\.showingDiarizationConsent, owner: owner, hidden: false),
                onConfirm: { downloads.confirmDiarization(settings: settings) },
                onCancel: { downloads.cancelDiarization() }
            )
            .modelDownloadDialog(
                isPresented: downloads.alertBinding(\.showingSherpaOnnxConsent, owner: owner, hidden: false),
                // Distinct copy: CPU-only (no ANE), a different download size,
                // and a different vendor than the shared FluidAudio message.
                messageKey: "settings.model_download.message_sherpa_onnx",
                onConfirm: { downloads.confirmSherpaOnnx(settings: settings) },
                onCancel: { downloads.cancelSherpaOnnx() }
            )
            .modelDownloadDialog(
                isPresented: downloads.alertBinding(\.showingVADConsent, owner: owner, hidden: false),
                onConfirm: { downloads.confirmVAD(settings: settings) },
                onCancel: { downloads.cancelVAD() }
            )
            .modelDownloadDialog(
                isPresented: downloads.alertBinding(\.showingWhisperCppConsent, owner: owner, hidden: false),
                // The shared message names FluidAudio; whisper.cpp weights come
                // from elsewhere and are much larger, so it gets its own text.
                messageKey: "settings.model_download.message_whisper_cpp",
                onConfirm: { downloads.confirmWhisperCpp(settings: settings) },
                onCancel: { downloads.cancelWhisperCpp() }
            )
            // Picking the engine has to also pick a size, since the size picker
            // only appears once whisper.cpp *is* the selected engine — i.e. after
            // the download it would otherwise have chosen for the user.
            .confirmationDialog(
                NSLocalizedString("settings.whisper_cpp.choose_model", comment: "Choose a Whisper model"),
                isPresented: downloads.alertBinding(\.showingWhisperCppModelChoice, owner: owner, hidden: false),
                titleVisibility: .visible
            ) {
                ForEach(WhisperCppModel.allCases) { model in
                    Button(Self.choiceLabel(for: model)) {
                        downloads.chooseWhisperCppModel(model, settings: settings)
                    }
                }
                Button(NSLocalizedString("common.cancel", comment: "Cancel"), role: .cancel) {
                    downloads.cancelWhisperCpp()
                }
            } message: {
                Text(NSLocalizedString("settings.model_download.message_whisper_cpp", comment: ""))
            }
            .fluidAudioModelDownloadConsent(downloads, owner: owner, settings: settings)
            .modelDownloadDialog(
                isPresented: downloads.alertBinding(\.showingStreamingDiarizationConsent, owner: owner, hidden: false),
                onConfirm: { downloads.confirmStreamingDiarization(settings: settings) },
                onCancel: {}
            )
            .kurnDialog(
                isPresented: downloads.alertBinding(\.showingStreamingDiarizationDeleteConfirm, owner: owner, hidden: false),
                iconSystemName: "trash.fill",
                iconTint: Theme.accent,
                title: NSLocalizedString("settings.models.delete_confirm", comment: "Confirm delete model"),
                message: NSLocalizedString("settings.models.delete_message", comment: "Re-download later"),
                primaryTitle: NSLocalizedString("settings.models.delete", comment: "Delete model"),
                primaryRole: .destructive,
                primaryAction: { Task { await downloads.confirmDeleteStreamingDiarization(settings: settings) } },
                secondaryTitle: NSLocalizedString("common.cancel", comment: "Cancel")
            )
            .errorAlert(downloads.alertBinding(\.error, owner: owner, hidden: nil), onOpenNetworkSettings: onOpenNetworkSettings)
    }

    /// Size to download, or a note that it's already on disk — so the cost of
    /// each option is visible before the user commits to one.
    private static func choiceLabel(for model: WhisperCppModel) -> String {
        let detail = WhisperCppModelDownloader.isInstalled(model)
            ? NSLocalizedString("settings.models.installed", comment: "Already downloaded")
            : ByteCountFormatter.string(fromByteCount: model.approximateBytes, countStyle: .file)
        return "\(model.displayName) · \(detail)"
    }
}

extension View {
    /// Attach the model-download consent dialogs and failure alert.
    /// `onOpenNetworkSettings` adds an Open Settings action to a download the
    /// large-transfer policy refused (see `errorAlert`).
    func modelDownloadAlerts(
        _ downloads: ModelDownloadController,
        owner: UUID,
        settings: AppSettings,
        onOpenNetworkSettings: (() -> Void)? = nil
    ) -> some View {
        modifier(ModelDownloadAlerts(
            owner: owner,
            downloads: downloads,
            settings: settings,
            onOpenNetworkSettings: onOpenNetworkSettings
        ))
    }
}

/// Download indicator backed by FluidAudio's byte-level progress reporting.
struct ModelDownloadProgressRow: View {
    let progress: ModelDownloadStatus?
    /// H7 PR 15: `nil` renders no cancel button (the row's previous shape),
    /// so a screen only needs to pass this once `ModelDownloadController`
    /// has something to cancel.
    var onCancel: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(phaseLabel)
                    .foregroundStyle(Theme.textSecondary)
                Spacer()
                if let onCancel {
                    Button(role: .cancel) {
                        onCancel()
                    } label: {
                        Text(NSLocalizedString("common.cancel", comment: "Cancel"))
                            .font(.footnote.weight(.semibold))
                    }
                    .buttonStyle(.borderless)
                }
            }
            if progress?.phase == .downloading, let fraction = progress?.fractionCompleted {
                ProgressView(value: fraction)
            } else {
                ProgressView()
            }
        }
    }

    private var phaseLabel: String {
        SpeakerModelStatus(progress: progress ?? .init(fractionCompleted: nil, phase: .preparing)).label
    }
}

private extension View {
    func modelDownloadDialog(
        isPresented: Binding<Bool>,
        messageKey: String = "settings.model_download.message",
        onConfirm: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) -> some View {
        kurnDialog(
            isPresented: isPresented,
            iconSystemName: "arrow.down.circle.fill",
            iconTint: Theme.info,
            title: NSLocalizedString("settings.model_download.title", comment: "One-time model download"),
            message: NSLocalizedString(messageKey, comment: ""),
            primaryTitle: NSLocalizedString("settings.model_download.allow", comment: "Allow and Download"),
            primaryAction: onConfirm,
            secondaryTitle: NSLocalizedString("common.cancel", comment: "Cancel"),
            secondaryAction: onCancel
        )
    }
}
