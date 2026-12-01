import Foundation
import KurnCore

/// Search results in meeting order, one hit per displayed segment (not per word).
struct TranscriptSearch: Equatable {
    let ids: [UUID]

    init(segments: [[TranscriptSegment]], query: String, speaker: String?) {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            ids = []
            return
        }
        ids = segments.joined().compactMap { segment in
            guard speaker == nil || segment.speakerLabel == speaker,
                  segment.text.range(of: query, options: [.caseInsensitive, .widthInsensitive]) != nil else { return nil }
            return segment.id
        }
    }

    /// SwiftUI's task(id:) cancels the pending sleep when a new query arrives.
    static func debouncedQuery(_ query: String, clock: any SleepClock = SystemClock()) async -> String? {
        do {
            try await clock.sleep(seconds: 0.3)
            try Task.checkCancellation()
            return query.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            return nil
        }
    }

    func accessibilityPosition(for selection: UUID?) -> String {
        String.localizedStringWithFormat(
            NSLocalizedString("transcript.search_count_accessibility", comment: "Current result of all results"),
            (index(of: selection).map { $0 + 1 } ?? 0), ids.count
        )
    }

    func index(of selection: UUID?) -> Int? {
        selection.flatMap { ids.firstIndex(of: $0) } ?? ids.indices.first
    }

    func target(from selection: UUID?, movingBy step: Int) -> UUID? {
        guard let index = index(of: selection), ids.indices.contains(index + step) else { return nil }
        return ids[index + step]
    }
}
