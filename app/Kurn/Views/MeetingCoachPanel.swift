//
//  MeetingCoachPanel.swift
//  Kurn
//
//  The meeting coach while recording: status, the one suggestion card on
//  screen, "what should I say" / wrap-up, and the live transcript with its
//  untranscribed gaps. All state lives in `MeetingCoachSession`; these views
//  only render and forward taps. The paper screen hosts them in a side column
//  (`MeetingCoachColumn`) or a bottom bar (`MeetingCoachBottomBar`).
//

import KurnCore
import SwiftUI

enum MeetingCoachPanelStyle {
    /// Legacy dark-only recorder panel.
    case dark
    /// Adaptive opaque surface for the paper recording screen.
    case adaptive
}

struct MeetingCoachPanel: View {
    let coach: MeetingCoachSession
    /// Reads the in-progress (not yet final) text from the live transcriber. A reader, not a
    /// value, so the screen hosting the panel does not re-render on every delta.
    let partialText: () -> String
    var style: MeetingCoachPanelStyle = .dark
    /// Set to `false` when the screen attaches `meetingCoachModals` itself, so switching
    /// layouts never drops or duplicates the budget alert or wrap-up sheet.
    var embedsModals: Bool = true

    @State private var downloadAlertOwner = UUID()
    @Environment(AppSettings.self) private var settings: AppSettings?

    private var secondaryText: Color { style == .dark ? .white.opacity(0.7) : Theme.textSecondary }

    var body: some View {
        let content = VStack(alignment: .leading, spacing: 12) {
            header
            if let card = coach.currentCard {
                MeetingCoachCardView(coach: coach, card: card, style: style)
                    .id(card.candidate.id)
                    .transition(.opacity)
            }
            MeetingCoachSpeakerHint(coach: coach, textColor: secondaryText)
            LiveTranscriptList(coach: coach, partialText: partialText, style: style)
        }
        .padding(14)
        .background(panelBackground)
        .kurnAnimation(.easeOut(duration: 0.25), value: coach.currentCardID)
        .onAppear { coach.refreshSpeakerModelAvailability() }

        if embedsModals {
            content.meetingCoachModals(coach: coach)
        } else {
            content
        }
    }

    @ViewBuilder
    private var panelBackground: some View {
        if style == .dark {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(.white.opacity(0.06))
        } else {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(Theme.surface)
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(Theme.separator, lineWidth: 0.75)
                )
        }
    }

    @ViewBuilder
    private var header: some View {
        if style == .adaptive {
            VStack(alignment: .leading, spacing: 10) {
                MeetingCoachStatusLine(coach: coach, showsCost: settings?.coachShowsLiveCost == true)
                HStack(spacing: 8) {
                    MeetingCoachAskButton(coach: coach)
                    MeetingCoachWrapUpButton(coach: coach)
                    if coach.isAsking || coach.isWrappingUp {
                        ProgressView().controlSize(.small)
                    }
                }
            }
        } else {
            HStack(spacing: 10) {
                MeetingCoachStatusLine(coach: coach, showsCost: settings?.coachShowsLiveCost == true, costColor: secondaryText)
                Spacer()
                MeetingCoachAskButton(coach: coach)
                MeetingCoachWrapUpButton(coach: coach)
            }
            .overlay(alignment: .bottomTrailing) {
                if coach.isAsking || coach.isWrappingUp {
                    ProgressView().tint(.white).offset(y: 24)
                }
            }
        }
    }
}

/// Above the live transcript while the speaker model is missing; tapping downloads it in one
/// step (it applies from the next recording).
struct MeetingCoachSpeakerHint: View {
    let coach: MeetingCoachSession
    var textColor: Color = Theme.textSecondary

    @State private var downloadAlertOwner = UUID()
    @Environment(AppSettings.self) private var settings: AppSettings?
    @Environment(ModelDownloadController.self) private var downloads: ModelDownloadController?

    var body: some View {
        if let hint = MeetingCoachSpeakerHintPresentation.hintText(
            isModelInstalled: coach.isSpeakerModelInstalled,
            hasLabeledSegments: coach.segments.contains { $0.speakerLabel != nil }
        ) {
            if let downloads, downloads.downloadingModel == .streamingDiarization {
                Text(downloads.streamingDiarizationStatus.label)
                    .font(.caption)
                    .foregroundStyle(textColor)
                    .accessibilityIdentifier("coach.speaker.hint")
            } else {
                Button {
                    if let downloads, let settings {
                        downloads.claimAlerts(for: downloadAlertOwner)
                        downloads.downloadSpeakerModel(.live, settings: settings)
                    }
                } label: {
                    Text(hint)
                        .font(.caption)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .buttonStyle(.plain)
                .foregroundStyle(textColor)
                .errorAlert(Binding(
                    get: { downloads?.alertOwner == downloadAlertOwner ? downloads?.error : nil },
                    set: { if downloads?.alertOwner == downloadAlertOwner { downloads?.error = $0 } }
                ))
                .underline()
                .accessibilityIdentifier("coach.speaker.hint")
            }
        }
    }
}

/// The AI state, always as text (never only a colour), and the estimated spend when asked for.
struct MeetingCoachStatusLine: View {
    let coach: MeetingCoachSession
    var showsCost: Bool
    var costColor: Color = Theme.textSecondary

    var body: some View {
        let presentation = MeetingCoachStatusPresentation(coach: coach)
        HStack(spacing: 8) {
            Label(presentation.text, systemImage: presentation.icon)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(presentation.tone.color)
                .lineLimit(2)
                .accessibilityIdentifier("coach.status.text")
            if showsCost {
                Spacer(minLength: 6)
                Text(String(format: NSLocalizedString("coach.cost.estimate", comment: "Estimated spend so far, e.g. 估算 US$0.01"), coach.cost.totalUSD))
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(costColor)
                    .accessibilityLabel(String(format: NSLocalizedString("coach.cost.accessibility", comment: "Spend so far"), coach.cost.totalUSD))
                    .accessibilityIdentifier("coach.cost")
            }
        }
    }
}

struct MeetingCoachAskButton: View {
    let coach: MeetingCoachSession

    var body: some View {
        Button {
            Task { await coach.askForCard() }
        } label: {
            Label(NSLocalizedString("coach.ask", comment: "What should I say"), systemImage: "lightbulb")
                .font(.footnote.weight(.semibold))
                .lineLimit(1)
        }
        .buttonStyle(.glassProminent)
        .tint(Theme.accent)
        .disabled(coach.isAsking || coach.isAIStopped || !coach.transcriptAvailable)
        .accessibilityIdentifier("coach.ask")
    }
}

struct MeetingCoachWrapUpButton: View {
    let coach: MeetingCoachSession

    var body: some View {
        Button {
            Task { await coach.requestWrapUp() }
        } label: {
            Label(NSLocalizedString("coach.wrapup", comment: "Wrap up"), systemImage: "text.badge.checkmark")
                .font(.footnote.weight(.semibold))
                .lineLimit(1)
        }
        .buttonStyle(.glass)
        .disabled(coach.isWrappingUp || coach.isAIStopped || !coach.transcriptAvailable)
        .accessibilityIdentifier("coach.wrapup")
    }
}

/// The scrolling live transcript. Follows the newest line only while the user is at the
/// bottom; after they scroll up it stays put and offers 回到最新.
struct LiveTranscriptList: View {
    let coach: MeetingCoachSession
    let partialText: () -> String
    let style: MeetingCoachPanelStyle
    /// Set in the bottom bar: the list is only as tall as its text, up to this height.
    var maxHeight: CGFloat?

    @State private var followsLatest = true
    @State private var contentHeight: CGFloat = 0

    private var secondaryText: Color { style == .dark ? .white.opacity(0.7) : Theme.textSecondary }
    private var mutedText: Color { style == .dark ? .white.opacity(0.45) : Theme.textTertiary }

    var body: some View {
        let partialText = partialText()
        ScrollViewReader { reader in
            ScrollView {
                // Not lazy: a LazyVStack left a stale text line on screen after the card above it was swiped away.
                VStack(alignment: .leading, spacing: 10) {
                    LiveTranscriptRows(coach: coach, style: style)
                    if !partialText.isEmpty {
                        Text(ChineseText.traditional(partialText))
                            .font(Theme.subheadline)
                            .foregroundStyle(secondaryText)
                    } else if coach.segments.isEmpty {
                        Text(NSLocalizedString("recorder.live_listening", comment: "Listening…"))
                            .font(Theme.subheadline)
                            .foregroundStyle(mutedText)
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
            }
            .frame(height: maxHeight.map { min(contentHeight, $0) })
            // Opening the column or panel mid-meeting starts at the newest line.
            .defaultScrollAnchor(.bottom)
            // Only the user's own scrolling changes whether we follow; new lines growing the
            // content would otherwise read as "not at the bottom" before we scroll to them.
            .onScrollPhaseChange { oldPhase, newPhase, context in
                guard newPhase == .idle, oldPhase != .idle else { return }
                let geometry = context.geometry
                followsLatest = geometry.contentOffset.y + geometry.containerSize.height >= geometry.contentSize.height - 24
            }
            .onChange(of: coach.segments.count) { if followsLatest { reader.scrollTo("bottom", anchor: .bottom) } }
            .onChange(of: partialText) { if followsLatest { reader.scrollTo("bottom", anchor: .bottom) } }
            .overlay(alignment: .bottom) {
                if !followsLatest {
                    Button {
                        followsLatest = true
                        withAnimation { reader.scrollTo("bottom", anchor: .bottom) }
                    } label: {
                        Label(NSLocalizedString("coach.transcript.latest", comment: "Jump back to the newest live transcript line"), systemImage: "arrow.down")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                    .padding(.bottom, 6)
                    .accessibilityIdentifier("coach.transcript.latest")
                }
            }
        }
    }
}

/// The final lines and gaps of the live transcript. Its own view, reading `coach` itself and
/// taking no partial text or closures, so a transcriber delta re-renders only the partial line
/// in `MeetingCoachPanel` instead of every row of a two-to-three-hour meeting.
private struct LiveTranscriptRows: View {
    let coach: MeetingCoachSession
    let style: MeetingCoachPanelStyle

    private var mutedText: Color { style == .dark ? .white.opacity(0.45) : Theme.textTertiary }
    private var bodyText: Color { style == .dark ? .white.opacity(0.9) : Theme.textPrimary }

    var body: some View {
        ForEach(LiveTranscriptRow.merged(segments: coach.segments, gaps: coach.gaps)) { row in
            switch row {
            case .segment(let segment):
                segmentRow(segment)
            case .gap(let gap):
                Label(
                    String(format: NSLocalizedString("coach.gap", comment: "Untranscribed span"), gap.start.clockDisplay, gap.end.clockDisplay),
                    systemImage: "wifi.slash"
                )
                .font(.caption)
                .foregroundStyle(Theme.warning)
            }
        }
    }

    @ViewBuilder
    private func segmentRow(_ segment: LiveTranscriptSegment) -> some View {
        let presentation = LiveTranscriptSegmentPresentation(
            segment: segment,
            selfSpeakerLabel: coach.selfSpeakerLabel
        )
        let rowContent = HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(segment.start.clockDisplay)
                .font(.caption.monospacedDigit())
                .foregroundStyle(mutedText)
            if let badge = presentation.badgeText {
                speakerBadge(badge, isSelf: presentation.isSelf)
            }
            Text(segment.text)
                .font(Theme.subheadline)
                .foregroundStyle(bodyText)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())

        if let speakerLabel = segment.speakerLabel,
           let actionTitle = presentation.menuActionTitle,
           let actionImage = presentation.menuActionSystemImage {
            Menu {
                Button {
                    if presentation.isSelf {
                        coach.clearSelfSpeaker()
                    } else {
                        coach.markSelfSpeaker(speakerLabel)
                    }
                } label: {
                    Label(actionTitle, systemImage: actionImage)
                }
            } label: {
                rowContent
            }
            .buttonStyle(.plain)
            .accessibilityHint(NSLocalizedString("coach.speaker.accessibility_hint", comment: "Tap to mark whether this is you"))
            .accessibilityIdentifier("coach.segment.\(Int(segment.start))")
        } else {
            rowContent
                .accessibilityIdentifier("coach.segment.\(Int(segment.start))")
        }
    }

    private func speakerBadge(_ text: String, isSelf: Bool) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(isSelf ? Color.white : (style == .dark ? Color.white.opacity(0.9) : Theme.textSecondary))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                Capsule()
                    .fill(isSelf ? Theme.accent : (style == .dark ? Color.white.opacity(0.14) : Theme.separator.opacity(0.6)))
            )
    }
}

extension MeetingCoachStatusTone {
    var color: Color {
        switch self {
        case .active: return Theme.success
        case .accent: return Theme.accent
        case .warning: return Theme.warning
        }
    }
}

extension View {
    /// Budget alert and wrap-up sheet. Attach once, on a view that stays put while the
    /// coach switches layouts; a nil coach presents nothing.
    func meetingCoachModals(coach: MeetingCoachSession?) -> some View {
        self
            .alert(
                String(format: NSLocalizedString("coach.budget.title", comment: "Spend warning title with amount"), coach?.budget.nextWarningAt ?? 0),
                isPresented: Binding(get: { coach?.isBudgetWarning ?? false }, set: { _ in })
            ) {
                Button(NSLocalizedString("coach.budget.continue", comment: "Keep the AI running")) {
                    coach?.continueAfterBudgetWarning()
                }
            } message: {
                Text(NSLocalizedString("coach.budget.message", comment: "AI stops in 5 minutes unless continued; recording continues"))
            }
            .sheet(isPresented: Binding(get: { coach?.wrapUp != nil }, set: { if !$0 { coach?.dismissWrapUp() } })) {
                if let wrapUp = coach?.wrapUp { WrapUpSheet(wrapUp: wrapUp) }
            }
    }
}

struct MeetingCoachCardView: View {
    let coach: MeetingCoachSession
    let card: CoachLedgerRecord
    let style: MeetingCoachPanelStyle
    /// The bottom bar keeps the suggestion to two lines until it is tapped.
    var collapsedLineLimit: Int?
    @State private var offset: CGFloat = 0

    private var cardID: UUID { card.candidate.id }
    // Read from the ledger, not view state, so the card looks the same after moving between rail, column and bar.
    private var expanded: Bool { card.events.contains { $0.kind == .expanded } }
    private var feedback: String? {
        for event in card.events { if case .feedback(let value) = event.kind { return value } }
        return nil
    }

    private var titleColor: Color { style == .dark ? .white : Theme.textPrimary }
    private var reasonColor: Color { style == .dark ? .white.opacity(0.8) : Theme.textSecondary }
    private var evidenceColor: Color { style == .dark ? .white.opacity(0.65) : Theme.textSecondary }
    private var cardFill: Color {
        style == .dark ? Theme.accent.opacity(0.22) : Theme.accent.opacity(0.11)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(card.candidate.shortText)
                .accessibilityIdentifier("coach.card.text")
                .font(.headline)
                .foregroundStyle(titleColor)
                .lineLimit(expanded ? nil : collapsedLineLimit)
                .frame(maxWidth: .infinity, alignment: .leading)
            if expanded {
                Text(card.candidate.reason)
                    .font(Theme.subheadline)
                    .foregroundStyle(reasonColor)
                ForEach(Array(card.candidate.evidence.enumerated()), id: \.offset) { _, evidence in
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(evidence.start.clockDisplay)–\(evidence.end.clockDisplay)")
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(Theme.warning)
                        Text(evidence.context)
                            .font(.caption)
                            .foregroundStyle(evidenceColor)
                            .lineLimit(4)
                    }
                }
                HStack(spacing: 12) {
                    feedbackButton(useful: true)
                    feedbackButton(useful: false)
                }
            }
        }
        .padding(14)
        .background(cardFill, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Theme.accent.opacity(style == .dark ? 0.25 : 0.22), lineWidth: 1)
        )
        .offset(x: offset)
        .opacity(1 - min(0.6, abs(offset) / 300))
        .contentShape(Rectangle())
        .onTapGesture {
            guard !expanded else { return }
            coach.expandCard(id: cardID)
        }
        .gesture(
            DragGesture(minimumDistance: 20)
                .onChanged { offset = $0.translation.width }
                .onEnded { value in
                    if abs(value.translation.width) > 120 {
                        coach.dismissCard(id: cardID)
                    } else {
                        offset = 0
                    }
                }
        )
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(NSLocalizedString("coach.card.hint", comment: "Tap to expand, swipe to dismiss"))
        .accessibilityAction(named: NSLocalizedString("coach.card.dismiss", comment: "Dismiss card")) {
            coach.dismissCard(id: cardID)
        }
    }

    private func feedbackButton(useful: Bool) -> some View {
        let value = useful ? "useful" : "inaccurate"
        return Button {
            coach.feedbackOnCard(id: cardID, useful: useful)
        } label: {
            Label(
                useful ? NSLocalizedString("coach.card.useful", comment: "Useful") : NSLocalizedString("coach.card.inaccurate", comment: "Inaccurate"),
                systemImage: useful ? "hand.thumbsup" : "hand.thumbsdown"
            )
        }
        .buttonStyle(.glass)
        .disabled(feedback != nil)
        .opacity(feedback == nil || feedback == value ? 1 : 0.4)
    }
}

private struct WrapUpSheet: View {
    let wrapUp: CoachWrapUpArguments
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(wrapUp.spokenText)
                    .font(.title3)
                    .textSelection(.enabled)
                    .padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .navigationTitle(NSLocalizedString("coach.wrapup", comment: "Wrap up"))
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(NSLocalizedString("common.done", comment: "Done")) { dismiss() }
                }
            }
        }
    }
}
