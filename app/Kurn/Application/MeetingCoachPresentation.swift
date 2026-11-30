//
//  MeetingCoachPresentation.swift
//  Kurn
//
//  Pure presentation state for the meeting coach's status line and bottom bar. Lives in `Application/` (beside `MeetingCoachSession`)
//  so both views share one source of truth for status wording and priority.
//

import Foundation
import KurnCore

enum MeetingCoachStatusTone: Equatable, Sendable {
    case active
    case accent
    case warning
}

struct MeetingCoachStatusPresentation: Equatable, Sendable {
    let text: String
    let icon: String
    let tone: MeetingCoachStatusTone
    let prioritizesStatus: Bool

    init(stopReason: MeetingCoachSession.StopReason?, connection: LiveConnectionState) {
        if let stopReason {
            switch stopReason {
            case .budget:
                text = NSLocalizedString("coach.status.stopped", comment: "AI stopped (budget)")
            case .quota:
                text = NSLocalizedString("coach.status.quota", comment: "AI stopped: this month's allowance is used up")
            case .unauthorized:
                text = NSLocalizedString("coach.status.unauthorized", comment: "AI stopped: signed out")
            case .accessMissing:
                text = NSLocalizedString("coach.status.accessMissing", comment: "AI stopped: the build lacks the Worker address or Access token")
            }
        } else {
            switch connection {
            case .live:
                text = NSLocalizedString("coach.status.live", comment: "Live")
            case .connecting:
                text = NSLocalizedString("coach.status.connecting", comment: "Connecting")
            case .reconnecting:
                text = NSLocalizedString("coach.status.paused", comment: "Transcript paused, reconnecting")
            case .stopped:
                text = NSLocalizedString("coach.status.ended", comment: "Ended")
            }
        }
        let degraded = stopReason != nil || connection == .reconnecting || connection == .stopped
        prioritizesStatus = degraded
        icon = degraded ? "pause.circle.fill" : "waveform"
        tone = degraded ? .warning : .active
    }

    @MainActor
    init(coach: MeetingCoachSession) {
        self.init(stopReason: coach.stopReason, connection: coach.connection)
    }
}

/// The bottom bar (portrait, iPhone): the AI status always as text, and the current card
/// unless the AI is stopped or disconnected, when a stale card would read as still live.
struct MeetingCoachBarPresentation: Equatable, Sendable {
    let status: MeetingCoachStatusPresentation
    let cardText: String?

    init(status: MeetingCoachStatusPresentation, cardText: String?) {
        self.status = status
        self.cardText = status.prioritizesStatus || cardText?.isEmpty != false ? nil : cardText
    }

    @MainActor
    init(coach: MeetingCoachSession) {
        self.init(status: MeetingCoachStatusPresentation(coach: coach), cardText: coach.currentCard?.candidate.shortText)
    }
}

/// One line of the live transcript, a final segment or an untranscribed gap, in time order.
enum LiveTranscriptRow: Identifiable {
    case segment(LiveTranscriptSegment)
    case gap(LiveTranscriptGap)

    var id: String {
        switch self {
        case .segment(let segment): return "s\(segment.start)"
        case .gap(let gap): return "g\(gap.start)"
        }
    }

    var start: TimeInterval {
        switch self {
        case .segment(let segment): return segment.start
        case .gap(let gap): return gap.start
        }
    }

    static func merged(segments: [LiveTranscriptSegment], gaps: [LiveTranscriptGap]) -> [LiveTranscriptRow] {
        (segments.map(Self.segment) + gaps.map(Self.gap)).sorted { $0.start < $1.start }
    }
}

/// Pure presentation model for one live transcript row's speaker badge and self-mark menu.
struct LiveTranscriptSegmentPresentation: Equatable, Sendable {
    let badgeText: String?
    let isSelf: Bool
    let menuActionTitle: String?
    let menuActionSystemImage: String?

    var canMarkSelf: Bool { menuActionTitle != nil }

    init(speakerLabel: String?, selfSpeakerLabel: String?) {
        guard let label = speakerLabel, !label.isEmpty else {
            self.badgeText = nil
            self.isSelf = false
            self.menuActionTitle = nil
            self.menuActionSystemImage = nil
            return
        }
        let markedSelf = label == selfSpeakerLabel
        self.isSelf = markedSelf
        self.badgeText = markedSelf
            ? NSLocalizedString("coach.speaker.self", comment: "Short label shown for the user's own turns")
            : label
        self.menuActionTitle = markedSelf
            ? NSLocalizedString("coach.speaker.not_me", comment: "Clear self speaker mark")
            : NSLocalizedString("coach.speaker.this_is_me", comment: "Mark speaker label as self")
        self.menuActionSystemImage = markedSelf ? "person.slash" : "person.fill.checkmark"
    }

    init(segment: LiveTranscriptSegment, selfSpeakerLabel: String?) {
        self.init(speakerLabel: segment.speakerLabel, selfSpeakerLabel: selfSpeakerLabel)
    }
}

/// Pure presentation for the one-line hint above the live transcript when the
/// speaker-tagging model is not yet installed.
enum MeetingCoachSpeakerHintPresentation {
    static func hintText(isModelInstalled: Bool, hasLabeledSegments: Bool) -> String? {
        guard !isModelInstalled && !hasLabeledSegments else { return nil }
        return NSLocalizedString(
            "coach.speaker.download_hint",
            comment: "Hint telling the user to download the speaker tagging model in Settings to mark This is me"
        )
    }
}
