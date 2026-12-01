//
//  SpeakerLabelsSettingsView.swift
//  Kurn
//
//  Two separate jobs that both put names on turns, each with its own model and
//  state: live labels while recording (Sortformer, used by "This is me") and
//  the post-meeting diarization the coach follow-up runs on the saved audio.
//  Both reuse `ModelDownloadController`'s consent and large-transfer rules.
//

import KurnCore
import SwiftUI

struct SpeakerLabelsSettingsView: View {
    @Environment(AppSettings.self) private var settings
    @State var downloadAlertOwner = UUID()
    @Environment(ModelDownloadController.self) private var downloads

    var focusedModel: FluidAudioDiarizationModel?

    var body: some View {
        Form {
            liveSection
            postMeetingSection
        }
        .navigationTitle(NSLocalizedString("settings.speaker_labels.title", comment: "Speaker labels"))
        .modelDownloadAlerts(downloads, owner: downloadAlertOwner, settings: settings)
    }

    var liveStatus: SpeakerModelStatus { downloads.streamingDiarizationStatus }

    @ViewBuilder
    private var liveSection: some View {
        let status = liveStatus
        Section {
            statusRow(
                title: ModelSet.streamingDiarization.downloadName,
                status: status,
                size: SpeakerModelStatus.sizeText(
                    bytes: downloads.installedSpeakerSizes[.streamingDiarization] ?? ModelDownloadController.sortformerDownloadBytes,
                    approximate: downloads.installedSpeakerSizes[.streamingDiarization] == nil
                ),
                idPrefix: "settings.coach.speaker_model"
            ) {
                downloads.claimAlerts(for: downloadAlertOwner)
                downloads.downloadSpeakerModel(.live, settings: settings)
            }
            if status == .installed {
                Button(role: .destructive) {
                    downloads.claimAlerts(for: downloadAlertOwner)
                    downloads.requestDeleteStreamingDiarization()
                } label: {
                    Text(NSLocalizedString("settings.models.delete", comment: "Delete model"))
                }
                .disabled(downloads.isDownloading)
                .accessibilityIdentifier("settings.coach.speaker_model.delete")
            }
            if downloads.downloadingModel == .streamingDiarization {
                ModelDownloadProgressRow(progress: downloads.downloadProgress, onCancel: downloads.cancelDownload)
            }
        } header: {
            Text(NSLocalizedString("settings.speaker_labels.live_header", comment: "Live labels while recording"))
        } footer: {
            Text(NSLocalizedString("settings.speaker_labels.live_footer", comment: "Explains live labels and This is me"))
        }
    }

    @ViewBuilder
    private var postMeetingSection: some View {
        let model = focusedModel ?? settings.fluidAudioDiarizationModel
        let status = downloads.status(for: model.requiredModelSet)
        Section {
            statusRow(
                title: model.displayName,
                status: status,
                size: SpeakerModelStatus.sizeText(
                    bytes: downloads.installedSpeakerSizes[model.requiredModelSet] ?? model.approximateBytes,
                    approximate: downloads.installedSpeakerSizes[model.requiredModelSet] == nil
                ),
                idPrefix: "settings.speaker_labels.post_meeting"
            ) {
                downloads.claimAlerts(for: downloadAlertOwner)
                if model == .pyannote {
                    downloads.downloadSpeakerModel(.postMeeting, settings: settings)
                } else {
                    downloads.selectFluidAudioDiarizationModel(model, settings: settings)
                }
            }
            LabeledContent(
                NSLocalizedString("settings.speaker_labels.engine", comment: "Current diarization engine"),
                value: settings.diarizationEngine.displayName
            )
            if downloads.downloadingModel == model.requiredModelSet {
                ModelDownloadProgressRow(progress: downloads.downloadProgress, onCancel: downloads.cancelDownload)
            }
        } header: {
            Text(NSLocalizedString("settings.speaker_labels.post_header", comment: "Post-meeting speaker separation"))
        } footer: {
            Text(NSLocalizedString("settings.speaker_labels.post_footer", comment: "Explains post-meeting diarization"))
        }
    }

    private func statusRow(
        title: String,
        status: SpeakerModelStatus,
        size: String,
        idPrefix: String,
        download: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                Text(size)
                    .font(.footnote)
                    .foregroundStyle(Theme.textSecondary)
            }
            Spacer()
            if status.canDownload || status == .installed {
                Text(status.label)
                    .foregroundStyle(Theme.textSecondary)
                    .accessibilityIdentifier("\(idPrefix).status")
            }
            if status.canDownload {
                Button(status.actionLabel, action: download)
                    .buttonStyle(.borderless)
                    .disabled(downloads.isDownloading)
                    .accessibilityIdentifier("\(idPrefix).download")
            }
        }
        .accessibilityElement(children: .contain)
    }
}
