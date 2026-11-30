//
//  MeetingDetailPaperNotes.swift
//  Kurn
//
//  Handwritten paper notes in `MeetingDetailView`: a strip of page previews,
//  an "add page" button for writing outside a recording, and the full-page
//  sheet that shows a page, plays the recording from the ink tapped, edits it
//  and shares it as PDF.
//

import KurnCore
import PencilKit
import SwiftUI
import UIKit

extension MeetingDetailView {
    /// Non-empty handwritten note pages saved for this meeting, oldest first.
    var savedPaperNotes: [PaperNote] {
        queriedPaperNotes.filter(\.hasStrokes)
    }

    var paperNotesSection: some View {
        let notes = savedPaperNotes
        return VStack(alignment: .leading, spacing: 10) {
            Divider()
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .accessibilityHidden(true)
            sectionLabel(NSLocalizedString("paper.notes.section", comment: "Handwritten Notes"))
                .padding(.horizontal, 20)
                .padding(.top, 4)
            if !notes.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 14) {
                        ForEach(notes) { note in
                            Button {
                                presentedPaperNote = PaperNoteSheet(note: note)
                            } label: {
                                PaperNotePreviewCard(note: note)
                            }
                            .buttonStyle(.plain)
                            .accessibilityHint(NSLocalizedString("paper.notes.open_hint", comment: "Opens full-page handwritten notes"))
                            .accessibilityIdentifier("detail.paper.note")
                            .contextMenu {
                                Button(role: .destructive) { deletePaperNote(note) } label: {
                                    Label(NSLocalizedString("paper.notes.delete", comment: "Delete page"), systemImage: "trash")
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 20)
                }
            }
            addPaperNoteButton
                .padding(.horizontal, 20)
        }
        .clearListRow(insets: EdgeInsets(top: 8, leading: 0, bottom: 4, trailing: 0))
    }

    private var addPaperNoteButton: some View {
        Button { presentedPaperNote = PaperNoteSheet(note: nil) } label: {
            HStack(spacing: 12) {
                ZStack {
                    Circle().fill(Theme.info.opacity(0.12)).frame(width: 34, height: 34)
                    Image(systemName: "pencil.and.scribble")
                        .font(.system(.footnote, design: .default, weight: .bold)).foregroundStyle(Theme.info)
                        .accessibilityHidden(true)
                }
                Text(NSLocalizedString("paper.notes.add", comment: "New handwritten page"))
                    .font(Theme.subheadline)
                    .foregroundStyle(Theme.textSecondary)
                Spacer()
            }
            .padding(14)
            .frame(maxWidth: .infinity)
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
                    .foregroundStyle(Theme.textTertiary.opacity(0.4))
            )
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("detail.paper.add")
    }

    func deletePaperNote(_ note: PaperNote) {
        do throws(AppError) {
            try MeetingLibrary(context: modelContext).deletePaperNote(note, in: meeting)
        } catch {
            actionError = error
        }
    }
}

/// What the handwritten-notes sheet opens: a saved page, or a new one when nil.
struct PaperNoteSheet: Identifiable {
    let id = UUID()
    let note: PaperNote?
}

/// Compact read-only preview thumbnail of one saved handwritten notes page.
/// Decodes and renders one bounded thumbnail per note revision inside `.task`
/// rather than decoding in SwiftUI `body`.
private struct PaperNotePreviewCard: View {
    let note: PaperNote
    @Environment(\.displayScale) private var displayScale
    @State private var thumbnailCache = PaperNoteThumbnailCache()
    @State private var thumbnail: UIImage?

    private var renderKey: String {
        "\(note.id.uuidString)-\(note.updatedAt.timeIntervalSinceReferenceDate)-\(note.strokeCount)-\(note.drawingData.count)-\(Int((displayScale * 100).rounded()))"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack {
                Color(uiColor: PaperCanvasContainerView.paperBackgroundColor)
                if let image = thumbnail {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .padding(6)
                        .accessibilityHidden(true)
                }
            }
            .frame(width: PaperNoteThumbnail.cardSize.width, height: PaperNoteThumbnail.cardSize.height)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Theme.separator, lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.06), radius: 6, y: 2)

            Text(String(
                format: NSLocalizedString("paper.notes.updated", comment: "Updated timestamp"),
                note.updatedAt.formatted(date: .abbreviated, time: .shortened)
            ))
            .font(Theme.caption2)
            .foregroundStyle(Theme.textSecondary)
            .lineLimit(1)
        }
        .frame(width: PaperNoteThumbnail.cardSize.width, alignment: .leading)
        .contentShape(Rectangle())
        .task(id: renderKey) {
            thumbnail = thumbnailCache.image(for: note, displayScale: displayScale)
        }
    }
}

/// Full-page sheet for one page of handwritten notes. Opens read-only, where
/// tapping ink plays the recording from when it was written; "Edit" turns on
/// the pen tools (a new page starts there). The read-only canvas is a
/// `PKCanvasView` with drawing disabled, so tall notes tile natively.
struct PaperNoteEditorView: View {
    let note: PaperNote?
    let meeting: Meeting
    let player: AudioPlayerService
    let onSeek: (Recording, TimeInterval) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(RecordingSessionController.self) private var recordingSession: RecordingSessionController?
    @State private var session: PaperNoteSession?
    @State private var toolState = PaperToolState()
    @State private var canvasController = PaperCanvasController()
    @State private var drawingCache = PaperNoteDrawingCache()
    @State private var shareItem: ShareItem?
    @State private var error: AppError?
    @State private var playbackBlockedNoticeID: UUID?

    private var recording: Recording? {
        guard let id = note?.recordingID else { return nil }
        return meeting.recordings.first { $0.id == id }
    }

    /// The live recorder still owns this page; a second writer would overwrite it.
    private var isBeingRecorded: Bool { recording?.isCaptureInProgress == true }

    private var canSeek: Bool {
        session == nil && recording?.isReadyForConsumption == true && note?.anchors.isEmpty == false
    }

    private var isPlayingThisRecording: Bool {
        guard let recording else { return false }
        return player.loadedFileName == recording.fileName
    }

    private var drawing: PKDrawing {
        if let session { return session.drawing }
        return note.map { drawingCache.drawing(for: $0) } ?? PKDrawing()
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if session != nil {
                    ViewThatFits(in: .horizontal) {
                        palette
                        ScrollView(.horizontal, showsIndicators: false) { palette }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                }
                PaperCanvasView(
                    drawing: drawing,
                    pageWidth: max(200, CGFloat(note?.pageWidth ?? PaperNote.defaultPageWidth)),
                    tool: toolState.makePKTool(),
                    isEditable: session != nil,
                    controller: canvasController,
                    onDrawingChange: { session?.drawingDidChange($0) },
                    onTap: canSeek ? { seek(at: $0) } : nil
                )
                .ignoresSafeArea(edges: .bottom)
            }
            .safeAreaInset(edge: .bottom) { footer }
            .navigationTitle(NSLocalizedString("paper.notes.title", comment: "Notes"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbar }
        }
        .presentationSizing(.page)
        .onAppear {
            if note == nil { startEditing() }
        }
        // Swiping the sheet away still saves the last strokes.
        .onDisappear { session?.finishInBackground() }
        .sheet(item: $shareItem) { item in ActivityView(items: item.urls) }
        .errorAlert($error)
    }

    private var palette: some View {
        PaperToolPalette(
            selection: $toolState,
            canUndo: canvasController.canUndo,
            canRedo: canvasController.canRedo,
            onUndo: { canvasController.undo() },
            onRedo: { canvasController.redo() }
        )
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .confirmationAction) {
            Button(NSLocalizedString("common.done", comment: "Done")) { finish() }
                .accessibilityIdentifier("paper.editor.done")
        }
        ToolbarItemGroup(placement: .topBarLeading) {
            Button { sharePDF() } label: {
                Label(NSLocalizedString("paper.notes.share_pdf", comment: "Share as PDF"), systemImage: "square.and.arrow.up")
            }
            .disabled(drawing.strokes.isEmpty)
            .accessibilityIdentifier("paper.editor.share")
            if session == nil, !isBeingRecorded {
                Button { startEditing() } label: {
                    Label(NSLocalizedString("paper.notes.edit", comment: "Edit"), systemImage: "pencil.tip.crop.circle")
                }
                .accessibilityIdentifier("paper.editor.edit")
            }
        }
    }

    @ViewBuilder
    private var footer: some View {
        if let noticeID = playbackBlockedNoticeID {
            hint(PlaybackBlockReason.recordingInProgress.message)
                .task(id: noticeID) {
                    try? await Task.sleep(for: .seconds(3))
                    if !Task.isCancelled, playbackBlockedNoticeID == noticeID {
                        playbackBlockedNoticeID = nil
                    }
                }
                .accessibilityIdentifier("paper.editor.playback.blocked_notice")
        } else if isPlayingThisRecording {
            HStack(spacing: 10) {
                Button { togglePlayback() } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("paper.editor.play")
                .accessibilityLabel(player.isPlaying
                    ? NSLocalizedString("recorder.pause", comment: "Pause")
                    : NSLocalizedString("recorder.resume", comment: "Resume"))
                Text(player.currentTime.clockDisplay)
                    .font(.footnote.monospacedDigit().weight(.semibold))
                    .contentTransition(.numericText())
            }
            .padding(.horizontal, 14)
            .glassEffect(.regular.interactive(), in: .capsule)
            .padding(.bottom, 8)
        } else if canSeek {
            hint(NSLocalizedString("paper.notes.seek_hint", comment: "Tap ink to play from when it was written"))
        } else if isBeingRecorded {
            hint(NSLocalizedString("paper.notes.recording_in_progress", comment: "Still recording; edit after it stops"))
        }
    }

    private func blockPlaybackIfRecording() -> Bool {
        guard PlaybackTransport.blockReason(
            sessionActive: recordingSession?.isActive ?? false,
            routerHasActiveSession: RecordingCommandRouter.shared.hasActiveSession
        ) != nil else {
            return false
        }
        playbackBlockedNoticeID = UUID()
        return true
    }

    private func togglePlayback() {
        if player.isPlaying {
            player.pause()
            return
        }
        guard !blockPlaybackIfRecording() else { return }
        player.play()
    }

    private func hint(_ text: String) -> some View {
        Text(text)
            .font(Theme.footnote)
            .foregroundStyle(Theme.textSecondary)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .glassEffect(.regular, in: .capsule)
            .padding(.bottom, 8)
    }

    private func startEditing() {
        guard session == nil, !isBeingRecorded else { return }
        session = PaperNoteSession(editing: note, meeting: meeting, modelContext: modelContext)
    }

    private func seek(at point: CGPoint) {
        guard let note, let recording,
              let offset = PaperNoteSeek.recordingOffset(at: point, in: drawing, anchors: note.anchors) else { return }
        guard !blockPlaybackIfRecording() else { return }
        onSeek(recording, offset)
    }

    private func finish() {
        guard let session else {
            dismiss()
            return
        }
        Task {
            if await session.finish() || !session.hasUnsavedChanges {
                dismiss()
            } else {
                error = session.lastSaveError ?? .persistenceFailed("paper note")
            }
        }
    }

    private func sharePDF() {
        let pageWidth = CGFloat(note?.pageWidth ?? PaperNote.defaultPageWidth)
        do {
            let url = try PaperNotePDF.temporaryFile(
                [(drawing, pageWidth)],
                suggestedName: "\(meeting.title)-\(NSLocalizedString("paper.notes.title", comment: "Notes"))"
            )
            shareItem = ShareItem(urls: [url])
        } catch {
            self.error = .persistenceFailed(error.localizedDescription)
        }
    }
}
