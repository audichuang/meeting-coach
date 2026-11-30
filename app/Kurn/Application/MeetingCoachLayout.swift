//
//  MeetingCoachLayout.swift
//  Kurn
//
//  Pure layout decisions for the coach on the recording screen: side column
//  (rail or expanded) versus bottom bar, where a grip drag lands, and the
//  persisted column state. Kept out of the views so the rules are unit-tested.
//

import CoreGraphics
import Foundation

enum MeetingCoachLayoutMode: Equatable {
    /// Narrow column beside the paper: the two coach buttons only.
    case rail
    /// Wide column beside the paper: status, buttons, card and live transcript.
    case expanded
    /// Portrait, iPhone, or a window too narrow for a column: a bar below the paper.
    case bottomBar
}

enum MeetingCoachLayout {
    static let railWidth: CGFloat = 64
    /// The grip strip on the column's paper-facing edge; it also serves as the gap to the paper.
    static let gripWidth: CGFloat = 44
    /// Narrowest paper worth writing on beside a column.
    static let minimumPaperWidth: CGFloat = 450
    /// Outer padding plus the grip between paper and column.
    static let sideChrome: CGFloat = 24 + gripWidth
    /// How far the grip has to travel toward or away from the paper to expand or collapse.
    static let resizeThreshold: CGFloat = 40

    /// The side column needs landscape and room for the expanded width next to usable
    /// paper, so expanding or collapsing never flips the layout to the bottom bar.
    static func mode(containerSize: CGSize, prefersRail: Bool) -> MeetingCoachLayoutMode {
        guard PaperCanvasMetrics.isLandscape(containerSize) else { return .bottomBar }
        let expandedWidth = PaperCanvasMetrics.coachColumnWidth(forContainerSize: containerSize)
        guard containerSize.width - expandedWidth - sideChrome >= minimumPaperWidth else { return .bottomBar }
        return prefersRail ? .rail : .expanded
    }

    /// Whether a grip dragged to `locationX` would move the column to the other side.
    static func crossesMidline(locationX: CGFloat, onLeading: Bool, containerWidth: CGFloat) -> Bool {
        onLeading ? locationX > containerWidth / 2 : locationX < containerWidth / 2
    }

    /// Where the column lands when the grip is released. Crossing the midline only moves
    /// it (keeping rail or expanded); otherwise dragging toward the paper expands and
    /// toward the screen edge collapses to the rail.
    static func resolveGripDrop(
        isRail: Bool,
        onLeading: Bool,
        locationX: CGFloat,
        translationX: CGFloat,
        containerWidth: CGFloat
    ) -> (isRail: Bool, onLeading: Bool) {
        if crossesMidline(locationX: locationX, onLeading: onLeading, containerWidth: containerWidth) {
            return (isRail, !onLeading)
        }
        let towardPaper = onLeading ? translationX : -translationX
        if towardPaper > resizeThreshold { return (false, onLeading) }
        if towardPaper < -resizeThreshold { return (true, onLeading) }
        return (isRail, onLeading)
    }
}

/// Where the coach shows on the recording screen; kept per device, not per meeting.
enum MeetingCoachDisplay {
    /// Before the rail existed: whether the live transcript was hidden. Read once by `migrate`.
    static let transcriptHiddenKey = "coach.transcriptHidden"
    static let panelOnLeadingKey = "coach.panelOnLeading"
    static let columnRailKey = "coach.columnRail"
    static let gripHintShownKey = "coach.gripHintShown"

    static func reset(_ defaults: UserDefaults) {
        for key in [transcriptHiddenKey, panelOnLeadingKey, columnRailKey, gripHintShownKey] {
            defaults.removeObject(forKey: key)
        }
    }

    /// Carries the old hide-transcript choice over to the column (hidden → rail,
    /// shown → expanded); a fresh install starts with the rail.
    static func migrate(_ defaults: UserDefaults) {
        guard defaults.object(forKey: columnRailKey) == nil else { return }
        let rail = (defaults.object(forKey: transcriptHiddenKey) as? Bool) ?? true
        defaults.set(rail, forKey: columnRailKey)
        defaults.removeObject(forKey: transcriptHiddenKey)
    }
}
