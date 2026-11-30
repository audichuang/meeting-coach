//
//  SpeakerModelPromptCard.swift
//  Kurn
//
//  The one-time, dismissible offer to download the live speaker model, shown at
//  the top of the meetings list (never while recording). "Download" is the
//  consent, so it skips the dialog; "Later" hides the card for good and the
//  Settings row still offers the download.
//

import SwiftUI

struct SpeakerModelPromptCard: View {
    @Environment(AppSettings.self) private var settings
    @Environment(ModelDownloadController.self) private var downloads

    var body: some View {
        @Bindable var downloads = downloads
        let status = downloads.streamingDiarizationStatus
        VStack(alignment: .leading, spacing: 10) {
            Text(NSLocalizedString("speaker.prompt.title", comment: "Download speaker labels model?"))
                .font(.headline)
            Text(NSLocalizedString("speaker.prompt.body", comment: "Explains live speaker labels"))
                .font(.subheadline)
                .foregroundStyle(Theme.textSecondary)
            if case .downloading = status {
                ModelDownloadProgressRow(progress: downloads.downloadProgress, onCancel: downloads.cancelDownload)
            } else {
                HStack {
                    Button(NSLocalizedString("speaker.prompt.later", comment: "Hide the prompt for good")) {
                        settings.speakerModelPromptDismissed = true
                    }
                    .accessibilityIdentifier("speaker.prompt.later")
                    Spacer()
                    Button(NSLocalizedString("speaker.prompt.download", comment: "Download now")) {
                        downloads.downloadStreamingDiarizationNow(settings: settings)
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("speaker.prompt.download")
                }
            }
        }
        .padding(16)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("speaker.prompt")
        .errorAlert($downloads.error)
    }
}
