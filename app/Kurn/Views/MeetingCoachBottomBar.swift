//
//  MeetingCoachBottomBar.swift
//  Kurn
//
//  The coach below the paper when there is no room for a side column (portrait,
//  iPhone, narrow windows): the AI state in words, the two coach buttons, and a
//  chevron that pulls up the live transcript. The bar sits in the layout under
//  the paper, so a card or the transcript shrinks the paper instead of covering ink.
//

import SwiftUI

struct MeetingCoachBottomBar: View {
    let coach: MeetingCoachSession
    let partialText: () -> String
    /// The transcript grows with its text up to this height.
    let maxTranscriptHeight: CGFloat
    @Binding var showsTranscript: Bool

    @Environment(AppSettings.self) private var settings: AppSettings?

    var body: some View {
        let presentation = MeetingCoachBarPresentation(coach: coach)
        VStack(alignment: .leading, spacing: 10) {
            if showsTranscript {
                MeetingCoachSpeakerHint(coach: coach)
                LiveTranscriptList(coach: coach, partialText: partialText, style: .adaptive, maxHeight: maxTranscriptHeight)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("coach.portrait.drawer")
            }
            if presentation.cardText != nil, let card = coach.currentCard {
                MeetingCoachCardView(coach: coach, card: card, style: .adaptive, collapsedLineLimit: 2)
                    .id(card.candidate.id)
                    .transition(.opacity)
            }
            HStack(spacing: 8) {
                MeetingCoachStatusLine(coach: coach, showsCost: showsTranscript && settings?.coachShowsLiveCost == true)
                    .layoutPriority(1)
                Spacer(minLength: 4)
                MeetingCoachAskButton(coach: coach)
                MeetingCoachWrapUpButton(coach: coach)
                transcriptToggle
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(Theme.surface)
                .overlay(
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .strokeBorder(Theme.separator, lineWidth: 0.75)
                )
        )
        .kurnAnimation(.easeOut(duration: 0.25), value: coach.currentCardID)
        .onAppear { coach.refreshSpeakerModelAvailability() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("coach.portrait.bar")
    }

    private var transcriptToggle: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) { showsTranscript.toggle() }
        } label: {
            Image(systemName: showsTranscript ? "chevron.down" : "chevron.up")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Theme.textSecondary)
                .accessibilityHidden(true)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(showsTranscript
            ? NSLocalizedString("coach.transcript.hide", comment: "Hide the live transcript")
            : NSLocalizedString("coach.transcript.show", comment: "Show the live transcript"))
        .accessibilityIdentifier(showsTranscript ? "coach.portrait.collapse" : "coach.portrait.expand")
    }
}
