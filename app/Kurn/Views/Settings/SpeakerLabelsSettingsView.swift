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
    @Environment(ModelDownloadController.self) private var downloads

    var body: some View {
        Form {
            liveSection
            postMeetingSection
        }
        .navigationTitle(NSLocalizedString("settings.speaker_labels.title", comment: "Speaker labels"))
        .onAppear { downloads.refreshStreamingDiarizationState() }
        .modelDownloadAlerts(downloads, settings: settings)
    }

    var liveStatus: SpeakerModelStatus { downloads.streamingDiarizationStatus }

    /// The pipeline diarizer used on saved audio.
    var postMeetingStatus: SpeakerModelStatus {
        SpeakerModelStatus.postMeeting(
            model: settings.fluidAudioDiarizationModel,
            isInstalled: downloads.isFluidAudioDiarizationInstalled(settings.fluidAudioDiarizationModel),
            downloadingModel: downloads.downloadingModel,
            failedModelSet: downloads.failedModelSet,
            fraction: downloads.downloadProgress?.fractionCompleted
        )
    }

    @ViewBuilder
    private var liveSection: some View {
        let status = liveStatus
        Section {
            statusRow(
                title: NSLocalizedString("settings.coach.speaker_model", comment: "Speaker tagging model"),
                status: status,
                size: SpeakerModelStatus.sizeText(bytes: status == .installed ? downloads.streamingDiarizationBytes : nil),
                idPrefix: "settings.coach.speaker_model"
            ) {
                downloads.downloadSpeakerModel(.live, settings: settings)
            }
            if status == .installed {
                Button(role: .destructive) {
                    downloads.requestDeleteStreamingDiarization()
                } label: {
                    Text(NSLocalizedString("settings.models.delete", comment: "Delete model"))
                }
                .disabled(downloads.isDownloading)
                .accessibilityIdentifier("settings.coach.speaker_model.delete")
            }
            if case .downloading = status {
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
        let status = postMeetingStatus
        let model = settings.fluidAudioDiarizationModel
        Section {
            statusRow(
                title: model.displayName,
                status: status,
                size: SpeakerModelStatus.sizeText(bytes: model.approximateBytes),
                idPrefix: "settings.speaker_labels.post_meeting"
            ) {
                if model == .pyannote {
                    downloads.downloadSpeakerModel(.postMeeting, settings: settings)
                } else {
                    downloads.selectDiarizationEngine(.fluidAudio, settings: settings)
                }
            }
            LabeledContent(
                NSLocalizedString("settings.speaker_labels.engine", comment: "Current diarization engine"),
                value: settings.diarizationEngine.displayName
            )
            if case .downloading = status {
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
            Text(status.label)
                .foregroundStyle(Theme.textSecondary)
                .accessibilityIdentifier("\(idPrefix).status")
            if status.canDownload {
                Button(NSLocalizedString("settings.coach.speaker_model_download", comment: "Download"), action: download)
                    .buttonStyle(.borderless)
                    .disabled(downloads.isDownloading)
                    .accessibilityIdentifier("\(idPrefix).download")
            }
        }
        .accessibilityElement(children: .contain)
    }
}
