//
//  PaperRecorderView.swift
//  Kurn
//
//  The "paper" recording screen (iPad and iPhone): an opaque writing surface fills
//  the screen while recording, Liquid Glass controls and the drawing tool
//  palette float above it, and the meeting coach sits beside the paper when
//  there is room (rail or expanded column) or in a bar below it otherwise.
//

import SwiftUI

struct PaperRecorderView: View {
    @Bindable var vm: RecorderViewModel
    let session: RecordingSessionController
    @Binding var showingPhotoCapture: Bool
    let onRequestDiscard: () -> Void

    @State private var toolState = PaperToolState()
    @State private var canvasController = PaperCanvasController()
    @State private var showsCoachTranscript = false
    @State private var showsCoachDropZone = false
    @State private var showingTitlePopover = false
    @State private var showingDocuments = false
    /// Recording time of the highlight just marked, shown briefly so the button explains itself.
    @State private var markedHighlightAt: TimeInterval?
    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.preferredPencilSqueezeAction) private var preferredSqueezeAction
    @Environment(\.preferredPencilDoubleTapAction) private var preferredDoubleTapAction
    @Environment(AppSettings.self) private var settings: AppSettings?
    /// When the last squeeze asked the coach, for the 10 s debounce.
    @State private var lastSqueezeAskAt: Date?
    @State private var squeezeHapticCount = 0
    @AppStorage(MeetingCoachDisplay.panelOnLeadingKey) private var coachOnLeading = false
    @AppStorage(MeetingCoachDisplay.columnRailKey) private var coachRail = true
    private static let coordinateSpace = "paperRecorder"

    private var paperAppearance: PaperAppearance {
        .resolve(followsSystemDarkMode: settings?.paperFollowsDarkMode ?? true, systemIsDark: systemColorScheme == .dark)
    }

    /// Pencil Pro squeeze asks 「我該說什麼」; the policy decides, and Pencil 2 never fires this.
    private func handleSqueeze(_ phase: PencilSqueezeGesturePhase) {
        var isEnded = false
        if case .ended = phase { isEnded = true }
        let now = Date()
        guard let coach = vm.coach,
              PaperSqueezePolicy.shouldAsk(
                  isEnded: isEnded,
                  settingEnabled: settings?.pencilSqueezeAsksCoach ?? true,
                  systemIgnoresSqueeze: preferredSqueezeAction == .ignore,
                  lastAskAt: lastSqueezeAskAt,
                  now: now
              ) else { return }
        lastSqueezeAskAt = now
        squeezeHapticCount += 1
        Task { await coach.askForCard() }
    }

    private var hasRecordingInProgress: Bool {
        vm.state != .idle || vm.isStarting
    }

    var body: some View {
        GeometryReader { proxy in
            let mode = vm.coach == nil
                ? MeetingCoachLayoutMode.bottomBar
                : MeetingCoachLayout.mode(containerSize: proxy.size, prefersRail: coachRail)
            let showsColumn = mode != .bottomBar
            ZStack {
                Theme.background.ignoresSafeArea()

                // Keep `paperStage` at a single stable SwiftUI identity across rotation and
                // every coach layout so `PKCanvasView` and its undo history are never torn
                // down: the column goes in a side slot, the bar below, paper stays in the middle.
                VStack(spacing: 8) {
                    HStack(spacing: 0) {
                        if showsColumn, coachOnLeading, let coach = vm.coach {
                            coachColumn(coach, containerSize: proxy.size)
                        }
                        paperStage
                        if showsColumn, !coachOnLeading, let coach = vm.coach {
                            coachColumn(coach, containerSize: proxy.size)
                        }
                    }
                    if !showsColumn {
                        bottomCoach(containerHeight: proxy.size.height)
                    }
                }
                .padding(.horizontal, showsColumn ? 12 : 8)
                .padding(.vertical, showsColumn ? 8 : 6)
                .overlay(alignment: coachOnLeading ? .trailing : .leading) {
                    if showsColumn, showsCoachDropZone {
                        dropZone(width: coachRail
                            ? MeetingCoachLayout.railWidth
                            : PaperCanvasMetrics.coachColumnWidth(forContainerSize: proxy.size))
                    }
                }
            }
            .coordinateSpace(.named(Self.coordinateSpace))
        }
        // Once, above every coach layout, so switching rail, column, side or bar never
        // drops or duplicates the budget warning or the wrap-up sheet.
        .meetingCoachModals(coach: vm.coach)
        .sheet(isPresented: $showingDocuments) {
            if let meeting = session.meeting { MeetingDocumentsSheet(meeting: meeting) }
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
    }

    private func coachColumn(_ coach: MeetingCoachSession, containerSize: CGSize) -> some View {
        MeetingCoachColumn(
            coach: coach,
            partialText: { vm.livePartialText },
            expandedWidth: PaperCanvasMetrics.coachColumnWidth(forContainerSize: containerSize),
            containerWidth: containerSize.width,
            coordinateSpace: Self.coordinateSpace,
            isRail: $coachRail,
            onLeading: $coachOnLeading,
            showsDropZone: $showsCoachDropZone,
            paperAppearance: paperAppearance
        )
    }

    private func dropZone(width: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 24, style: .continuous)
            .fill(Theme.info.opacity(0.12))
            .strokeBorder(Theme.info.opacity(0.6), style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
            .frame(width: width)
            .padding(12)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private func bottomCoach(containerHeight: CGFloat) -> some View {
        if let coach = vm.coach {
            MeetingCoachBottomBar(
                coach: coach,
                partialText: { vm.livePartialText },
                maxTranscriptHeight: containerHeight * 0.45,
                showsTranscript: $showsCoachTranscript
            )
        } else if vm.isLiveTranscriptionRequested, !vm.livePartialText.isEmpty {
            Text(vm.livePartialText)
                .font(Theme.footnote)
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(1)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .glassEffect(.regular, in: .capsule)
        }
    }

    // MARK: - Paper stage & floating Liquid Glass chrome

    private var paperStage: some View {
        ZStack(alignment: .top) {
            PaperCanvasView(
                drawing: vm.paperNotes.drawing,
                pageWidth: CGFloat(vm.paperNotes.pageWidth),
                tool: toolState.makePKTool(),
                appearance: paperAppearance,
                isEditable: true,
                controller: canvasController,
                onDrawingChange: { vm.paperNotes.drawingDidChange($0) }
            )
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.black.opacity(0.08), lineWidth: 0.75)
            )
            .shadow(color: .black.opacity(0.08), radius: 12, y: 4)
            .onPencilSqueeze { handleSqueeze($0) }
            .onPencilDoubleTap { _ in toolState.applyPencilDoubleTap(preferredDoubleTapAction) }
            .sensoryFeedback(.impact(weight: .light), trigger: squeezeHapticCount)

            GlassEffectContainer(spacing: 8) {
                VStack(spacing: 8) {
                    // One row where the paper is wide enough (iPad landscape), else the palette sits below.
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) {
                            titleCapsule
                            Spacer(minLength: 0)
                            toolPalette(compact: false)
                            Spacer(minLength: 0)
                            controlsCapsule
                        }
                        VStack(spacing: 8) {
                            topControlBar
                            // A narrow iPhone gets the compact palette (colours and redo behind menus) so nothing is cut off.
                            ViewThatFits(in: .horizontal) {
                                toolPalette(compact: false)
                                toolPalette(compact: true)
                            }
                        }
                    }
                    statusBanners
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .environment(\.colorScheme, PaperCanvasMetrics.paperColorScheme(paperAppearance))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func toolPalette(compact: Bool) -> some View {
        PaperToolPalette(
            selection: $toolState,
            canUndo: canvasController.canUndo,
            canRedo: canvasController.canRedo,
            onUndo: { canvasController.undo() },
            onRedo: { canvasController.redo() },
            compact: compact,
            appearance: paperAppearance
        )
    }

    /// One row when it fits (iPad, iPhone landscape); on a narrow iPhone the
    /// title capsule and the recording controls take a row each instead of
    /// pushing the paper off screen.
    private var topControlBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                titleCapsule
                Spacer(minLength: 6)
                controlsCapsule
            }
            VStack(spacing: 8) {
                HStack { titleCapsule; Spacer(minLength: 0) }
                HStack { Spacer(minLength: 0); controlsCapsule }
            }
        }
    }

    /// Status island: a still red dot (amber pause glyph when paused), the elapsed time and
    /// the title, whose menu holds edit title, minimize and discard.
    private var titleCapsule: some View {
        HStack(spacing: 8) {
            if !hasRecordingInProgress {
                Button(role: .cancel) {
                    session.discard()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Theme.textPrimary)
                        .accessibilityHidden(true)
                        .frame(width: 32, height: 32)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(NSLocalizedString("common.cancel", comment: "Cancel"))
                .accessibilityIdentifier("recorder.discard")
            }

            statusPill

            Menu {
                Button {
                    showingTitlePopover = true
                } label: {
                    Label(NSLocalizedString("paper.title.edit", comment: "Edit meeting title"), systemImage: "pencil")
                }
                if session.meeting != nil {
                    Button {
                        showingDocuments = true
                    } label: {
                        Label(NSLocalizedString("detail.attachments.add", comment: "Add a document"), systemImage: "doc.badge.plus")
                    }
                    .accessibilityIdentifier("recorder.documents")
                }
                Button {
                    session.minimize()
                } label: {
                    Label(NSLocalizedString("recorder.minimize", comment: "Minimize the recorder"), systemImage: "chevron.down")
                }
                .disabled(!session.canMinimize)
                .accessibilityIdentifier("recorder.minimize")
                if hasRecordingInProgress {
                    Divider()
                    Button(role: .destructive) {
                        onRequestDiscard()
                    } label: {
                        Label(
                            NSLocalizedString("recorder.discard", comment: "Discard the in-progress recording"),
                            systemImage: "trash"
                        )
                    }
                    .accessibilityIdentifier("recorder.discard")
                }
            } label: {
                HStack(spacing: 4) {
                    Text(vm.meetingTitle.isEmpty
                         ? NSLocalizedString("recorder.add_title", comment: "Add title…")
                         : vm.meetingTitle)
                        .font(Theme.subheadlineEmphasized)
                        .foregroundStyle(vm.meetingTitle.isEmpty ? Theme.textSecondary : Theme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 160, alignment: .leading)
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.textSecondary)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 32)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(NSLocalizedString("paper.title.menu", comment: "Meeting options"))
            .accessibilityValue(vm.meetingTitle)
            .accessibilityIdentifier("recorder.title.menu")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .glassEffect(.regular.interactive(), in: .capsule)
        .popover(isPresented: $showingTitlePopover) {
            titleEditorPopover
        }
    }

    /// 標記, 拍照, 暫停／繼續 and 結束. Stopping saves, so it stays one tap.
    private var controlsCapsule: some View {
        HStack(spacing: 6) {
            Button {
                vm.markHighlight()
                markedHighlightAt = vm.elapsed
            } label: {
                Image(systemName: "bookmark.fill")
                    .font(.body.weight(.semibold))
                    .imageScale(.small)
                    .foregroundStyle(vm.state == .recording ? Theme.highlight : Theme.textTertiary)
                    .accessibilityHidden(true)
                    .frame(width: 32, height: 32)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(vm.state != .recording)
            .sensoryFeedback(.success, trigger: vm.highlightCount)
            .accessibilityLabel(NSLocalizedString("recorder.highlight", comment: "Highlight"))

            Button {
                showingPhotoCapture = true
            } label: {
                Image(systemName: "camera.fill")
                    .font(.body.weight(.semibold))
                    .imageScale(.small)
                    .foregroundStyle(vm.state == .recording ? Theme.textPrimary : Theme.textTertiary)
                    .accessibilityHidden(true)
                    .frame(width: 32, height: 32)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(vm.state != .recording)
            .accessibilityLabel(NSLocalizedString("recorder.photo", comment: "Photo"))

            Button {
                vm.togglePause()
            } label: {
                Image(systemName: vm.state == .paused ? "play.fill" : "pause.fill")
                    .font(.body.weight(.semibold))
                    .imageScale(.small)
                    .foregroundStyle(vm.state == .idle ? Theme.textTertiary : Theme.textPrimary)
                    .accessibilityHidden(true)
                    .frame(width: 32, height: 32)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(vm.state == .idle)
            .accessibilityLabel(
                vm.state == .paused
                    ? NSLocalizedString("recorder.resume", comment: "Resume")
                    : NSLocalizedString("recorder.pause", comment: "Pause")
            )
            .accessibilityIdentifier("recorder.pause")

            Button {
                vm.stopAndSave()
            } label: {
                Label(NSLocalizedString("recorder.end", comment: "End and save the recording"), systemImage: "stop.fill")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(vm.state == .idle ? Theme.textTertiary : Theme.record)
                    .padding(.horizontal, 8)
                    .frame(height: 32)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(vm.state == .idle)
            .accessibilityIdentifier("recorder.stop")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .glassEffect(.regular.interactive(), in: .capsule)
    }

    /// Still (never pulsing) so it does not draw the eye across the table, but always says
    /// in words that this is a recording.
    private var statusPill: some View {
        let isPaused = vm.state == .paused
        return HStack(spacing: 6) {
            if isPaused {
                Image(systemName: "pause.fill")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(Theme.warning)
                    .accessibilityHidden(true)
                Text(NSLocalizedString("recorder.paused", comment: "Paused"))
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Theme.warning)
            } else {
                Circle()
                    .fill(vm.state == .recording ? Theme.record : Theme.textTertiary)
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
            }
            Text(vm.elapsed.clockDisplay)
                .font(.footnote.monospacedDigit().weight(.semibold))
                .foregroundStyle(Theme.textPrimary)
                .contentTransition(.numericText())
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(statusAccessibilityLabel)
        .accessibilityIdentifier("recorder.timer")
    }

    /// 「錄音中 12:34」 only once audio is actually being recorded.
    private var statusAccessibilityLabel: String {
        let time = vm.elapsed.clockDisplay
        switch vm.state {
        case .recording:
            return String(format: NSLocalizedString("recorder.status.recording_accessibility", comment: "VoiceOver: recording, e.g. 錄音中 12:34"), time)
        case .paused:
            return String(format: NSLocalizedString("recorder.status.paused_accessibility", comment: "VoiceOver: paused, e.g. 已暫停 12:34"), time)
        default:
            return time
        }
    }

    @ViewBuilder
    private var statusBanners: some View {
        if vm.isStarting {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(NSLocalizedString("recorder.connecting", comment: "Setting up the microphone before recording starts"))
                    .font(.footnote)
                    .foregroundStyle(Theme.textSecondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .glassEffect(.regular, in: .capsule)
        }
        if let markedHighlightAt {
            Label(
                String(format: NSLocalizedString("recorder.highlight.marked", comment: "Marked a highlight at %@; it shows in the transcript after the meeting"), markedHighlightAt.clockDisplay),
                systemImage: "bookmark.fill"
            )
            .font(.footnote.weight(.medium))
            .foregroundStyle(Theme.textPrimary)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .glassEffect(.regular, in: .capsule)
            .task(id: markedHighlightAt) {
                try? await Task.sleep(for: .seconds(3))
                if !Task.isCancelled { self.markedHighlightAt = nil }
            }
            .accessibilityIdentifier("recorder.highlight.notice")
        }
        if let banner = vm.pauseBanner {
            HStack(spacing: 10) {
                Label(banner.message, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(Theme.warning)
                if banner.showsResumeAction {
                    Button(NSLocalizedString("recorder.resume", comment: "Resume")) {
                        vm.togglePause()
                    }
                    .font(.footnote.weight(.semibold))
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .accessibilityIdentifier("recorder.banner.resume")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .glassEffect(.regular, in: .capsule)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("recorder.pause.banner")
        }
    }

    private var titleEditorPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(NSLocalizedString("paper.title.edit", comment: "Edit meeting title"))
                .font(Theme.footnoteEmphasized)
                .foregroundStyle(Theme.textSecondary)
            TextField(
                NSLocalizedString("recorder.add_title", comment: "Add title…"),
                text: $vm.meetingTitle
            )
            .textFieldStyle(.roundedBorder)
            .frame(minWidth: 240)
            .accessibilityLabel(NSLocalizedString(
                "recorder.title_field.accessibility_label",
                comment: "Meeting title text field (VoiceOver)"
            ))
            .onSubmit { showingTitlePopover = false }
        }
        .padding(16)
        .presentationCompactAdaptation(.popover)
    }
}
