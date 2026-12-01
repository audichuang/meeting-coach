//
//  LiveTranscriptionSettingsSection.swift
//  Kurn
//
//  The on-device live transcript preview switch and model picker. Shown on the
//  Recording screen while the meeting coach is off, and always under
//  Transcription > Other transcription methods.
//

import SwiftUI

struct LiveTranscriptionSettingsSection: View {
    @Environment(AppSettings.self) private var settings
    let downloadAlertOwner: UUID
    @Environment(ModelDownloadController.self) private var downloads
    var headerKey = "settings.recording_section_live_transcription"
    var showsModelControls = true

    var body: some View {
        Section {
            Toggle(
                NSLocalizedString("settings.live_transcription", comment: "Live transcription"),
                isOn: Binding(
                    get: { settings.liveTranscriptionEnabled },
                    set: {
                        downloads.claimAlerts(for: downloadAlertOwner)
                        downloads.setLiveTranscriptionEnabled($0, settings: settings)
                    }
                )
            )
            .disabled(downloads.isDownloading)
            if showsModelControls {
                FluidAudioLiveSettingsControls(downloadAlertOwner: downloadAlertOwner)
            } else if let guidance = FluidAudioModelPresentation.liveLanguageGuidance(
                settings.fluidAudioLiveModel, language: settings.defaultLanguage
            ) {
                LabeledContent(
                    NSLocalizedString("settings.fluid_audio.live_model", comment: ""),
                    value: settings.fluidAudioLiveModel.displayName
                )
                Text(verbatim: guidance)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if FluidAudioModelPresentation.downloadSection(for: downloads.downloadingModel) == .live {
                ModelDownloadProgressRow(progress: downloads.downloadProgress, onCancel: downloads.cancelDownload)
            }
        } header: {
            Text(NSLocalizedString(headerKey, comment: "Section header"))
        } footer: {
            Text(NSLocalizedString("settings.live_transcription_footer", comment: "Explains the live transcription preview"))
        }
    }
}
