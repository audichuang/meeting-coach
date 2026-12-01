import Foundation
import KurnCore
import Testing
@testable import Kurn

@MainActor
struct TranscriptSnapshotCacheTests {
    @Test func moreThanEightTranscriptsAreDecodedOnlyWhenIdentityOrBytesChange() throws {
        var decodeCount = 0
        let cache = TranscriptSnapshotCache { data in
            decodeCount += 1
            return JSONStorage.decodeAuthoritative([TranscriptSegment].self, from: data)
        }
        let segment = TranscriptSegment(speakerLabel: "A", startTime: 0, endTime: 5, text: "Synthetic")
        let data = try #require(JSONStorage.encodeAuthoritative([segment]))
        var sources = (0..<10).map { _ in TranscriptSnapshotCache.TranscriptSource(id: UUID(), data: data) }

        let initial = cache.snapshots(for: sources)
        #expect(initial.count == 10)
        #expect(initial.values.allSatisfy { $0.segments == [segment] && !$0.isUnreadable })
        #expect(decodeCount == 10)

        // Simulate repeated view evaluations and a different recording order.
        for _ in 0..<5 { _ = cache.snapshots(for: Array(sources.reversed())) }
        #expect(decodeCount == 10)

        var corrected = segment
        corrected.text = "Corrected synthetic"
        let correctedData = try #require(JSONStorage.encodeAuthoritative([corrected]))
        let changedID = sources[0].id
        sources[0] = .init(id: changedID, data: correctedData)
        let updated = cache.snapshots(for: sources)
        #expect(updated[changedID]?.segments == [corrected])
        #expect(decodeCount == 11)

        let removed = sources.removeLast()
        let replacement = TranscriptSnapshotCache.TranscriptSource(id: UUID(), data: data)
        sources.append(replacement)
        let replaced = cache.snapshots(for: sources)
        #expect(replaced[removed.id] == nil)
        #expect(replaced[replacement.id]?.segments == [segment])
        #expect(decodeCount == 12)
        sources.append(removed)
        _ = cache.snapshots(for: sources)
        #expect(decodeCount == 13, "removed transcripts are evicted")
    }

    @Test func snapshotsPreserveCorruptionAndEmptyTranscriptDistinction() {
        let unreadable = TranscriptSnapshotCache.TranscriptSource(id: UUID(), data: Data("not JSON".utf8))
        let empty = TranscriptSnapshotCache.TranscriptSource(id: UUID(), data: Data())
        let cache = TranscriptSnapshotCache()
        let snapshots = cache.snapshots(for: [unreadable, empty])
        #expect(snapshots[unreadable.id]?.segments.isEmpty == true)
        #expect(snapshots[unreadable.id]?.isUnreadable == true)
        #expect(snapshots[empty.id]?.segments.isEmpty == true)
        #expect(snapshots[empty.id]?.isUnreadable == false)
    }
}
