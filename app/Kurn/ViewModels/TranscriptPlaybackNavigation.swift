import Foundation
import Observation

/// The list observes only the active ID; viewport changes invalidate only the
/// return button, not the transcript's rows.
@MainActor
@Observable
final class TranscriptPlaybackNavigation {
    private(set) var activeID: UUID?
    private var visibleIDs: Set<UUID> = []

    func updateActiveID(_ id: UUID?) {
        if activeID != id { activeID = id }
    }

    func updateVisibleIDs(_ ids: [UUID]) {
        let visible = Set(ids)
        if visibleIDs != visible { visibleIDs = visible }
    }

    var returnTarget: UUID? {
        guard let activeID, !visibleIDs.contains(activeID) else { return nil }
        return activeID
    }
}
