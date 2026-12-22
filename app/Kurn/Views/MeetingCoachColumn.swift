//
//  MeetingCoachColumn.swift
//  Kurn
//
//  The coach beside the paper in landscape. Two widths: the rail (just 我該說什麼
//  and 收尾) and the expanded column (status, card, live transcript). A grip on
//  the paper-facing edge is the only way to resize or move it: drag toward the
//  paper to expand, toward the screen edge to collapse, past the middle of the
//  screen to move it to the other side. Changes land on release only, so the
//  paper is resized once rather than on every drag frame.
//

import SwiftUI

struct MeetingCoachColumn: View {
    let coach: MeetingCoachSession
    let partialText: () -> String
    let expandedWidth: CGFloat
    let containerWidth: CGFloat
    /// Named coordinate space of the recording screen, where the midline is measured.
    let coordinateSpace: String
    @Binding var isRail: Bool
    @Binding var onLeading: Bool
    /// True while a drag would move the column; the screen draws the drop zone.
    @Binding var showsDropZone: Bool
    /// The tip floats over the paper, so it takes the paper's colour scheme.
    var paperAppearance: PaperAppearance = .light

    /// Resets by itself when the drag is cancelled (rotation, a system gesture), unlike @State.
    @GestureState(resetTransaction: Transaction(animation: .spring(duration: 0.35))) private var dragOffset: CGFloat = 0
    @AppStorage(MeetingCoachDisplay.gripHintShownKey) private var gripHintShown = false
    @State private var gripHintWidth: CGFloat = 0

    var body: some View {
        HStack(spacing: 0) {
            if !onLeading { grip }
            Group {
                if isRail {
                    MeetingCoachRail(coach: coach, onLeading: onLeading)
                        .frame(width: MeetingCoachLayout.railWidth)
                } else {
                    MeetingCoachPanel(coach: coach, partialText: partialText, style: .adaptive, embedsModals: false)
                        .frame(width: expandedWidth)
                }
            }
            .frame(maxHeight: .infinity, alignment: isRail ? .center : .top)
            if onLeading { grip }
        }
        .offset(x: dragOffset)
        .onChange(of: dragOffset == 0) { if dragOffset == 0 { showsDropZone = false } }
        .sensoryFeedback(.selection, trigger: isRail)
        .sensoryFeedback(.selection, trigger: onLeading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("coach.landscape.column")
    }

    private var grip: some View {
        Capsule()
            .fill(Theme.textTertiary)
            .frame(width: 5, height: 40)
            .frame(width: MeetingCoachLayout.gripWidth, height: 88)
            .contentShape(Rectangle())
            .frame(maxHeight: .infinity)
            .overlay {
                if !gripHintShown {
                    // Beside the grip, on the paper side.
                    let shift = (MeetingCoachLayout.gripWidth + gripHintWidth) / 2
                    gripHint.offset(x: onLeading ? shift : -shift)
                }
            }
            .onTapGesture { commit(isRail: !isRail, onLeading: onLeading) }
            .highPriorityGesture(
                DragGesture(minimumDistance: 6, coordinateSpace: .named(coordinateSpace))
                    .updating($dragOffset) { value, offset, _ in offset = value.translation.width }
                    .onChanged { value in
                        showsDropZone = MeetingCoachLayout.crossesMidline(
                            locationX: value.location.x, onLeading: onLeading, containerWidth: containerWidth
                        )
                    }
                    .onEnded { value in
                        let drop = MeetingCoachLayout.resolveGripDrop(
                            isRail: isRail,
                            onLeading: onLeading,
                            locationX: value.location.x,
                            translationX: value.translation.width,
                            containerWidth: containerWidth
                        )
                        commit(isRail: drop.isRail, onLeading: drop.onLeading)
                    }
            )
            .contextMenu { gripActions }
            .accessibilityElement()
            .accessibilityLabel(NSLocalizedString("coach.grip.label", comment: "Handle of the coach column"))
            .accessibilityHint(NSLocalizedString("coach.grip.hint", comment: "Drag this to expand or move the coach"))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { commit(isRail: !isRail, onLeading: onLeading) }
            .accessibilityAction(named: Text(toggleTitle)) { commit(isRail: !isRail, onLeading: onLeading) }
            .accessibilityAction(named: Text(moveTitle)) { commit(isRail: isRail, onLeading: !onLeading) }
            .accessibilityIdentifier("coach.column.grip")
            // Shown once: gone after a few seconds or the first use of the grip.
            .task {
                guard !gripHintShown else { return }
                try? await Task.sleep(for: .seconds(6))
                if !Task.isCancelled { withAnimation { gripHintShown = true } }
            }
    }

    @ViewBuilder
    private var gripActions: some View {
        Button(toggleTitle, systemImage: isRail ? "arrow.left.and.right" : "arrow.right.and.line.vertical.and.arrow.left") {
            commit(isRail: !isRail, onLeading: onLeading)
        }
        Button(moveTitle, systemImage: onLeading ? "arrow.right" : "arrow.left") {
            commit(isRail: isRail, onLeading: !onLeading)
        }
    }

    /// Sits on the paper side of the grip, pointing at it.
    private var gripHint: some View {
        Text(NSLocalizedString("coach.grip.hint", comment: "Drag this to expand or move the coach"))
            .font(.caption.weight(.medium))
            .foregroundStyle(Theme.textPrimary)
            .fixedSize()
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .glassEffect(.regular, in: .capsule)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { gripHintWidth = $0 }
            .environment(\.colorScheme, PaperCanvasMetrics.paperColorScheme(paperAppearance))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .transition(.opacity)
    }

    private var toggleTitle: String {
        isRail
            ? NSLocalizedString("coach.grip.expand", comment: "Expand the coach column")
            : NSLocalizedString("coach.grip.collapse", comment: "Collapse the coach column to the rail")
    }

    private var moveTitle: String {
        onLeading
            ? NSLocalizedString("coach.grip.move_right", comment: "Move the coach column to the right")
            : NSLocalizedString("coach.grip.move_left", comment: "Move the coach column to the left")
    }

    private func commit(isRail newRail: Bool, onLeading newLeading: Bool) {
        showsDropZone = false
        gripHintShown = true
        withAnimation(.spring(duration: 0.35)) {
            isRail = newRail
            onLeading = newLeading
        }
    }
}

/// The narrow column: 我該說什麼 and 收尾 with tiny captions, and the AI state in words
/// when it is not live. A new automatic card only badges the lightbulb; the card opens in
/// a popover when the user taps it, so nothing covers the ink unasked.
private struct MeetingCoachRail: View {
    let coach: MeetingCoachSession
    let onLeading: Bool

    @State private var showsCard = false
    /// The card the user last opened; a different current card shows the badge.
    @State private var seenCardID: UUID?

    /// No badge for a card left over after the AI stopped; the status text explains instead.
    private var hasUnseenCard: Bool {
        coach.currentCardID != nil && coach.currentCardID != seenCardID
            && !MeetingCoachStatusPresentation(coach: coach).prioritizesStatus
    }

    var body: some View {
        let status = MeetingCoachStatusPresentation(coach: coach)
        VStack(spacing: 14) {
            askButton
            railButton(
                systemImage: "text.badge.checkmark",
                caption: NSLocalizedString("coach.wrapup", comment: "Wrap up"),
                identifier: "coach.wrapup"
            ) { Task { await coach.requestWrapUp() } }
            .disabled(coach.isWrappingUp || coach.isAIStopped || !coach.transcriptAvailable)
            if coach.isAsking || coach.isWrappingUp {
                ProgressView().controlSize(.small)
            }
            if coach.connection != .live || coach.stopReason != nil {
                Text(status.text)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(status.tone.color)
                    .multilineTextAlignment(.center)
                    .lineLimit(4)
                    .minimumScaleFactor(0.8)
                    .accessibilityIdentifier("coach.status.text")
            }
        }
        .padding(.vertical, 14)
        .padding(.horizontal, 4)
        .frame(maxWidth: .infinity)
        .glassEffect(.regular, in: .rect(cornerRadius: 24, style: .continuous))
        // A presented popover would block the budget alert and the wrap-up sheet.
        .onChange(of: coach.isBudgetWarning) { if coach.isBudgetWarning { showsCard = false } }
        .onChange(of: coach.wrapUp != nil) { if coach.wrapUp != nil { showsCard = false } }
        .onChange(of: coach.currentCardID) { if coach.currentCardID == nil { showsCard = false } }
    }

    private var askButton: some View {
        railButton(
            systemImage: "lightbulb",
            caption: NSLocalizedString("coach.ask", comment: "What should I say"),
            identifier: "coach.rail.ask"
        ) {
            if coach.currentCardID != nil {
                openCard()
            } else {
                Task {
                    await coach.askForCard()
                    if coach.currentCardID != nil { openCard() }
                }
            }
        }
        .overlay(alignment: .topTrailing) {
            if hasUnseenCard {
                Circle()
                    .fill(Theme.highlight)
                    .frame(width: 10, height: 10)
                    .offset(x: -8, y: 2)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityValue(hasUnseenCard ? NSLocalizedString("coach.card.ready", comment: "A suggestion card is ready") : "")
        .disabled(coach.currentCardID == nil && (coach.isAsking || coach.isAIStopped || !coach.transcriptAvailable))
        .popover(isPresented: $showsCard, arrowEdge: onLeading ? .leading : .trailing) {
            if let card = coach.currentCard {
                MeetingCoachCardView(coach: coach, card: card, style: .adaptive)
                    .id(card.candidate.id)
                    .frame(width: 320)
                    .padding(12)
                    .presentationCompactAdaptation(.popover)
            }
        }
    }

    private func openCard() {
        seenCardID = coach.currentCardID
        showsCard = true
    }

    private func railButton(
        systemImage: String,
        caption: String,
        identifier: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.body.weight(.semibold))
                    .frame(width: 44, height: 36)
                    .accessibilityHidden(true)
                Text(caption)
                    .font(.caption2)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
            }
            .foregroundStyle(Theme.textPrimary)
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(caption)
        .accessibilityIdentifier(identifier)
    }
}
