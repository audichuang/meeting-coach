import Foundation
import KurnCore

/// A meeting detail's working set can exceed the model's eight-transcript cache.
/// Keep the decoded content and integrity status together, invalidating by exact
/// bytes (correction can modify a transcript in place without changing its ID).
@MainActor
final class TranscriptSnapshotCache {
    struct TranscriptSource {
        let id: UUID
        let data: Data
    }

    struct DecodedTranscriptSnapshot {
        let segments: [TranscriptSegment]
        let isUnreadable: Bool
    }

    private struct Entry {
        let data: Data
        let snapshot: DecodedTranscriptSnapshot
    }

    private var entries: [UUID: Entry] = [:]
    private let decode: (Data) -> JSONDecodeOutcome<[TranscriptSegment]>

    init(decode: @escaping (Data) -> JSONDecodeOutcome<[TranscriptSegment]> = {
        JSONStorage.decodeAuthoritative([TranscriptSegment].self, from: $0)
    }) {
        self.decode = decode
    }

    func snapshots(for sources: [TranscriptSource]) -> [UUID: DecodedTranscriptSnapshot] {
        var current: [UUID: Entry] = [:]
        for source in sources {
            if let cached = entries[source.id], cached.data == source.data {
                current[source.id] = cached
            } else {
                let outcome = decode(source.data)
                current[source.id] = Entry(
                    data: source.data,
                    snapshot: DecodedTranscriptSnapshot(segments: outcome.decodedValue ?? [], isUnreadable: outcome.isUnreadable)
                )
            }
        }
        entries = current
        return current.mapValues(\.snapshot)
    }
}
