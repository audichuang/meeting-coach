import Foundation
import KurnCore
import Testing

struct TranscriptSegmentJumpTests {
    private let segments = [
        TranscriptSegment(speakerLabel: "A", startTime: 0, endTime: 10, text: "a"),
        TranscriptSegment(speakerLabel: "B", startTime: 12, endTime: 20, text: "b"),
        TranscriptSegment(speakerLabel: "A", startTime: 30, endTime: 40, text: "c")
    ]

    @Test func jumpLandsOnTheSegmentStartedLatestBeforeTheTime() {
        #expect(segments.segmentID(at: 15) == segments[1].id)
        #expect(segments.segmentID(at: 25) == segments[1].id)
        #expect(segments.segmentID(at: 30) == segments[2].id)
    }

    @Test func jumpBeforeTheFirstSegmentLandsOnIt() {
        #expect(segments.segmentID(at: -1) == segments[0].id)
        #expect([TranscriptSegment]().segmentID(at: 5) == nil)
    }
}
