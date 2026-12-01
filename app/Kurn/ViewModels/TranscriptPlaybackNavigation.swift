import Foundation
import Observation

/// The list observes only the active ID; viewport changes invalidate only the
/// return button, not the transcript's rows.
@MainActor
@Observable
final class TranscriptPlaybackNavigation {
    private(set) var activeID: UUID?
    private var anchorID: UUID?
    private var visibleIDs: Set<UUID> = []

    func updatePosition(_ position: TranscriptPlaybackPosition) {
        if activeID != position.activeID { activeID = position.activeID }
        if anchorID != position.anchorID { anchorID = position.anchorID }
    }

    func updateVisibleIDs(_ ids: [UUID]) {
        let visible = Set(ids)
        if visibleIDs != visible { visibleIDs = visible }
    }

    var returnTarget: UUID? {
        guard let anchorID, !visibleIDs.contains(anchorID) else { return nil }
        return anchorID
    }
}
