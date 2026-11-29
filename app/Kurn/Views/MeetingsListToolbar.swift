//
//  MeetingsListToolbar.swift
//  Kurn
//
//  The meetings list's native toolbar, kept to what is used every day: the
//  owner found nine buttons too many to read. Ask and Record stay out at the
//  bottom (a `ToolbarSpacer` gives Record its own glass group); select,
//  import, documents and sort sit in one "more" menu; filters moved to the
//  date chips row (`MeetingsListView.dateChips`).
//
//  This lives in its own file because `MeetingsListView.swift` is already close
//  to the SwiftLint file-length limit. The members it reaches for are therefore
//  declared non-private over there.
//

import KurnCore
import SwiftData
import SwiftUI

extension MeetingsListView {

    @ToolbarContentBuilder
    var listToolbar: some ToolbarContent {
        if listSelection.isActive {
            selectionToolbar
        } else {
            browsingToolbar
        }
    }

    @ToolbarContentBuilder
    var browsingToolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) { moreMenu }
        // Splits the shared glass background so the menu and settings read as
        // two separate controls rather than one segmented capsule.
        ToolbarSpacer(.fixed, placement: .topBarTrailing)
        ToolbarItem(placement: .topBarTrailing) { settingsButton }

        // On iPad-regular width the same picker is `FolderSidebarView`'s
        // split-view column (D6), reached from the system sidebar button, so
        // this button would only open a sheet duplicating it.
        if horizontalSizeClass != .regular {
            ToolbarItem(placement: .bottomBar) { libraryButton }
        }
        if settings.semanticSearchEnabled {
            ToolbarItem(placement: .bottomBar) { askButton }
        }
        // Everything above shares one glass capsule; the flexible spacer pushes
        // the record button to the trailing edge *and* gives it its own.
        ToolbarSpacer(.flexible, placement: .bottomBar)
        ToolbarItem(placement: .bottomBar) { recordButton }
    }

    // MARK: - Primary action

    /// The record button, deliberately alone in its glass group and tinted with
    /// the brand accent so it stays the loudest thing on screen. While a
    /// recording runs minimized it says so and re-opens it, rather than
    /// reading "Record" over an action that cannot start a second capture.
    var recordButton: some View {
        Button(action: startRecording) {
            if recordingSession.isActive {
                Label(
                    recordingSession.isPaused
                        ? NSLocalizedString("recorder.mini.paused", comment: "Mini recorder bar: paused")
                        : NSLocalizedString("recorder.mini.recording", comment: "Mini recorder bar: recording"),
                    systemImage: recordingSession.isPaused ? "pause.circle.fill" : "waveform"
                )
            } else {
                Label(
                    NSLocalizedString("meetings.record", comment: "Record"),
                    systemImage: "record.circle.fill"
                )
            }
        }
        .labelStyle(.titleAndIcon)
        .tint(Theme.accent)
        .buttonStyle(.glassProminent)
        .accessibilityHint(recordingSession.isActive
            ? NSLocalizedString("recorder.mini.hint", comment: "Opens the full recorder")
            : "")
        .accessibilityIdentifier("meetings.record")
    }

    /// Create the meeting the recorder will record into, then start the
    /// session. While a recording is already running (minimized to the mini
    /// bar) the button re-opens it instead of creating a second meeting. A
    /// failed save surfaces through `saveError` and opens no recorder, since
    /// there would be no committed meeting to record into.
    func startRecording() {
        guard !recordingSession.isActive else {
            recordingSession.expand()
            return
        }
        do throws(AppError) {
            let meeting = try MeetingLibrary(context: modelContext)
                .createMeeting(title: "", language: settings.defaultLanguage)
            recordingSession.begin(meeting: meeting)
        } catch {
            saveError = error
        }
    }

    // MARK: - Bottom bar

    /// Opens `FolderSidebarView`. The label mirrors the active selection
    /// (built-in bucket icon or folder icon + name) so the user always sees
    /// what they're looking at.
    var libraryButton: some View {
        Button { showingSidebar = true } label: {
            Label(selectionTitle, systemImage: selectionSystemImage)
        }
        .labelStyle(.titleAndIcon)
        .accessibilityLabel(NSLocalizedString("meetings.bucket", comment: "Library"))
        .accessibilityValue(selectionTitle)
        .accessibilityIdentifier("meetings.library")
    }

    /// The less frequent list actions, one tap further away.
    var moreMenu: some View {
        Menu {
            selectButton
            importAudioButton
            documentsButton
            sortMenu
        } label: {
            Label(NSLocalizedString("detail.more_options", comment: "More options"), systemImage: "ellipsis")
        }
        .accessibilityIdentifier("meetings.more")
    }

    var askButton: some View {
        Button { showingAsk = true } label: {
            Label(
                NSLocalizedString("meetings.ask", comment: "Ask"),
                systemImage: "bubble.left.and.text.bubble.right"
            )
        }
        .accessibilityIdentifier("meetings.ask")
    }

    var documentsButton: some View {
        Button { showingDocuments = true } label: {
            Label(
                NSLocalizedString("documents.title", comment: "Documents"),
                systemImage: "doc.text"
            )
        }
        .accessibilityIdentifier("navigation.documents")
    }

    // MARK: - Navigation bar

    var sortMenu: some View {
        Menu {
            Picker(
                NSLocalizedString("meetings.sort", comment: "Sort"),
                selection: Binding(
                    get: { settings.meetingsSortOrder },
                    set: { settings.meetingsSortOrder = $0 }
                )
            ) {
                ForEach(MeetingsSortOrder.allCases) { order in
                    Label(order.displayName, systemImage: order.systemImage).tag(order)
                }
            }
        } label: {
            Label(
                NSLocalizedString("meetings.sort", comment: "Sort"),
                systemImage: "arrow.up.arrow.down"
            )
        }
        .accessibilityLabel(NSLocalizedString("meetings.sort", comment: "Sort"))
    }

    /// Imports audio from Files (Voice Memos can also share straight in).
    var importAudioButton: some View {
        Button { showingAudioImporter = true } label: {
            Label(
                NSLocalizedString("import_audio.button", comment: "Import an audio file as a new meeting"),
                systemImage: "square.and.arrow.down"
            )
        }
        .accessibilityIdentifier("meetings.importAudio")
    }

    var settingsButton: some View {
        Button { showingSettings = true } label: {
            Label(
                NSLocalizedString("settings.title", comment: "Settings"),
                systemImage: "gearshape"
            )
        }
        // `ScreenshotUITests.testSettings` taps this by identifier; it moved
        // here from the old hand-rolled bottom bar and must keep the name.
        .accessibilityIdentifier("nav.settings")
    }
}
