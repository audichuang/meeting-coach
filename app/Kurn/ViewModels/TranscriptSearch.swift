import Foundation
import KurnCore

/// Search results in meeting order, one hit per displayed segment (not per word).
struct TranscriptSearch: Equatable {
    let ids: [UUID]

    init(segments: [[TranscriptSegment]], query: String, speaker: String?) {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            ids = []
            return
        }
        ids = segments.joined().compactMap { segment in
            guard speaker == nil || segment.speakerLabel == speaker,
                  segment.text.range(of: query, options: .caseInsensitive) != nil else { return nil }
            return segment.id
        }
    }

    func index(of selection: UUID?) -> Int? {
        selection.flatMap { ids.firstIndex(of: $0) } ?? ids.indices.first
    }

    func target(from selection: UUID?, movingBy step: Int) -> UUID? {
        guard let index = index(of: selection), ids.indices.contains(index + step) else { return nil }
        return ids[index + step]
    }
}
