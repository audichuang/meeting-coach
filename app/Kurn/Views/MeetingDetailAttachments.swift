//
//  MeetingDetailAttachments.swift
//  Kurn
//
//  The Recordings tab's "Documents" section: the PDFs attached to the
//  meeting, each opening in Quick Look, swipe to delete, and an "Add PDF"
//  row that opens the Files picker. Isolated here, like
//  `MeetingDetailPhotos.swift`, so the main view file stays under
//  SwiftLint's file-length limit. It only renders: state and actions are
//  `MeetingAttachmentsViewModel`'s, the row's text is
//  `MeetingAttachment.detailsText`.
//

import KurnCore
import SwiftUI

extension MeetingDetailView {
    @ViewBuilder
    var attachmentsSection: some View {
        DetailSectionHeader(
            title: NSLocalizedString("detail.attachments", comment: "Documents attached to the meeting"),
            count: meeting.sortedAttachments.isEmpty ? nil : meeting.sortedAttachments.count,
            actionTitle: attachments.isImporting
                ? NSLocalizedString("detail.attachments.adding", comment: "Adding PDF")
                : NSLocalizedString("detail.attachments.add", comment: "Add PDF"),
            actionIcon: "doc.badge.plus",
            isBusy: attachments.isImporting,
            isDisabled: attachments.isImporting,
            identifier: "detail.attachments.add",
            action: { attachments.requestImport() }
        )
        .id(MaterialsSummary.MaterialKind.documents)
        .clearListRow(insets: EdgeInsets(top: 16, leading: 20, bottom: 4, trailing: 20))
        ForEach(meeting.sortedAttachments) { attachment in
            Button { attachments.preview(attachment) } label: {
                AttachmentRow(attachment: attachment)
            }
            .buttonStyle(.plain)
            .accessibilityHint(NSLocalizedString("detail.attachments.open_hint", comment: "Opens the document"))
            .clearListRow(insets: EdgeInsets(top: 4, leading: 20, bottom: 4, trailing: 20))
            .swipeActions(edge: .trailing) {
                Button(role: .destructive) { attachments.delete(attachment, context: modelContext) } label: {
                    Label(NSLocalizedString("common.delete", comment: "Delete"), systemImage: "trash")
                }
            }
        }
        Color.clear.frame(height: 16).clearListRow(insets: EdgeInsets()).accessibilityHidden(true)
    }
}

/// One attached document: its name, page count and size, and a note when no
/// text could be read from it (it then adds nothing to the summary).
private struct AttachmentRow: View {
    let attachment: MeetingAttachment

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "doc.richtext")
                .font(Theme.title3)
                .foregroundStyle(Theme.info)
                .frame(width: 34)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(attachment.displayName)
                    .font(Theme.subheadlineEmphasized)
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(2)
                Text(attachment.detailsText)
                    .font(Theme.caption)
                    .foregroundStyle(Theme.textSecondary)
                if !attachment.hasExtractedText {
                    Label(
                        NSLocalizedString("detail.attachments.no_text", comment: "No readable text in the document"),
                        systemImage: "exclamationmark.triangle"
                    )
                    .font(Theme.caption)
                    .foregroundStyle(Theme.warning)
                }
            }
            Spacer()
        }
        .padding(12)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .contentShape(Rectangle())
    }
}
