//
//  MeetingDocumentsSheet.swift
//  Kurn
//
//  Adds reference documents to a meeting: files or pasted text. Opened from
//  the meeting's Documents section before a meeting and from the recorder's
//  title menu during one; the coach reads them from its next call on
//  (`CoachMessages.background`).
//

import KurnCore
import QuickLook
import SwiftData
import SwiftUI

struct MeetingDocumentsSheet: View {
    let meeting: Meeting
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @State private var documents = MeetingAttachmentsViewModel()

    /// The recorder's meeting lives in the session's context, so its documents must too.
    private var context: ModelContext { meeting.modelContext ?? modelContext }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button { documents.requestImport() } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(NSLocalizedString("detail.attachments.choose_file", comment: "Choose a document from Files"))
                                Text(NSLocalizedString("detail.attachments.file_types", comment: "Accepted document types"))
                                    .font(Theme.caption)
                                    .foregroundStyle(Theme.textSecondary)
                            }
                        } icon: {
                            Image(systemName: "folder").accessibilityHidden(true)
                        }
                    }
                    .accessibilityIdentifier("documents.chooseFile")
                    // The system button reads the clipboard without the "Allow Paste" prompt.
                    PasteButton(payloadType: String.self) { items in
                        let text = items.joined(separator: "\n\n")
                        Task { await documents.importPasted(text, into: meeting, context: context) }
                    }
                    .labelStyle(.titleAndIcon)
                    .buttonBorderShape(.capsule)
                    .accessibilityIdentifier("documents.paste")
                } footer: {
                    Text(NSLocalizedString("detail.attachments.sheet_footer", comment: "Who reads the documents, where the text goes, the coach's limit"))
                }
                .disabled(documents.isImporting)

                Section(NSLocalizedString("detail.attachments", comment: "Documents attached to the meeting")) {
                    ForEach(meeting.sortedAttachments) { attachment in
                        Button { documents.preview(attachment) } label: {
                            AttachmentRow(attachment: attachment)
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint(NSLocalizedString("detail.attachments.open_hint", comment: "Opens the document"))
                        .listRowInsets(EdgeInsets())
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) { documents.delete(attachment, context: context) } label: {
                                Label(NSLocalizedString("common.delete", comment: "Delete"), systemImage: "trash")
                            }
                        }
                    }
                    if documents.isImporting {
                        ProgressView(NSLocalizedString("detail.attachments.adding", comment: "Adding a document"))
                    } else if meeting.attachments.isEmpty {
                        Text(NSLocalizedString("detail.attachments.empty", comment: "No documents attached yet"))
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
            }
            .navigationTitle(NSLocalizedString("detail.attachments.add", comment: "Add a document"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(NSLocalizedString("common.done", comment: "Done")) { dismiss() }
                }
            }
        }
        .interactiveDismissDisabled(documents.isImporting)
        .fileImporter(
            isPresented: $documents.isShowingImporter,
            allowedContentTypes: [.pdf] + TextDocumentReader.contentTypes,
            allowsMultipleSelection: true
        ) { result in
            Task { await documents.importPicked(result, into: meeting, context: context) }
        }
        .quickLookPreview($documents.previewURL)
        .errorAlert($documents.error)
    }
}
