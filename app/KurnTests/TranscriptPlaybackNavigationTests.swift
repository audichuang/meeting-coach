import Foundation
import KurnCore
import Observation
import Synchronization
import Testing
@testable import Kurn

@MainActor
struct TranscriptPlaybackNavigationTests {
    @Test func activeIDPublishesOnlyOnSegmentChangesAndNotViewportChanges() {
        let first = TranscriptSegment(speakerLabel: "A", startTime: 0, endTime: 5, text: "First")
        let second = TranscriptSegment(speakerLabel: "A", startTime: 5, endTime: 9, text: "Second")
        let timeline = PlaybackTimeline(segments: [first, second], highlightTimes: [], photoTimes: [], duration: 10)
        let navigation = TranscriptPlaybackNavigation()
        navigation.updatePosition(timeline.transcriptPosition(at: 1))
        #expect(navigation.activeID == first.id)

        let mutations = Mutex(0)
        withObservationTracking {
            _ = navigation.activeID
        } onChange: {
            mutations.withLock { $0 += 1 }
        }
        // 0.1 s ticks inside one segment and scrolling do not invalidate active ID.
        for tick in 11..<50 {
            navigation.updatePosition(timeline.transcriptPosition(at: Double(tick) / 10))
        }
        navigation.updateVisibleIDs([first.id, second.id])
        #expect(mutations.withLock { $0 } == 0)
        navigation.updatePosition(timeline.transcriptPosition(at: 5))
        #expect(mutations.withLock { $0 } == 1)
        #expect(navigation.activeID == second.id)
        navigation.updatePosition(timeline.transcriptPosition(at: 9))
        #expect(navigation.activeID == nil)
    }

    @Test func silentGapHasReturnTargetButNoHighlight() {
        let first = TranscriptSegment(speakerLabel: "A", startTime: 5, endTime: 9, text: "First")
        let second = TranscriptSegment(speakerLabel: "A", startTime: 15, endTime: 20, text: "Second")
        let timeline = PlaybackTimeline(segments: [first, second], highlightTimes: [], photoTimes: [], duration: 25)
        let navigation = TranscriptPlaybackNavigation()
        navigation.updatePosition(timeline.transcriptPosition(at: 12))
        #expect(navigation.activeID == nil)
        #expect(navigation.returnTarget == first.id)
        navigation.updateVisibleIDs([first.id])
        #expect(navigation.returnTarget == nil)
        navigation.updateVisibleIDs([])
        #expect(navigation.returnTarget == first.id)
        navigation.updatePosition(timeline.transcriptPosition(at: 24))
        #expect(navigation.activeID == nil)
        #expect(navigation.returnTarget == second.id)
    }

    @Test func loadedZeroPositionAndLeadingSilenceStillHaveReturnTargets() {
        let first = TranscriptSegment(speakerLabel: "A", startTime: 5, endTime: 9, text: "First")
        let line = PlaybackTimeline(segments: [first], highlightTimes: [], photoTimes: [], duration: 10)
        let navigation = TranscriptPlaybackNavigation()
        navigation.updatePosition(line.transcriptPosition(at: 0))
        #expect(navigation.activeID == nil)
        #expect(navigation.returnTarget == first.id)
        navigation.updatePosition(line.transcriptPosition(at: nil))
        #expect(navigation.returnTarget == nil)

        let zero = TranscriptSegment(speakerLabel: "A", startTime: 0, endTime: 1, text: "Zero")
        let fromZero = PlaybackTimeline(segments: [zero], highlightTimes: [], photoTimes: [], duration: 10)
        navigation.updatePosition(fromZero.transcriptPosition(at: 0))
        #expect(navigation.activeID == zero.id)
        #expect(navigation.returnTarget == zero.id)
    }

    @Test func returnTargetOnlyExistsIfTheActiveLineIsOutsideTheViewport() {
        let navigation = TranscriptPlaybackNavigation()
        let first = UUID()
        let second = UUID()
        #expect(navigation.returnTarget == nil)
        navigation.updatePosition(.init(activeID: first, anchorID: first))
        #expect(navigation.returnTarget == first)
        navigation.updateVisibleIDs([first, second])
        #expect(navigation.returnTarget == nil)
        navigation.updateVisibleIDs([second])
        #expect(navigation.returnTarget == first)
        navigation.updateVisibleIDs([second])
        navigation.updatePosition(.init(activeID: second, anchorID: second))
        #expect(navigation.returnTarget == nil)
        navigation.updatePosition(.init(activeID: nil, anchorID: nil))
        #expect(navigation.returnTarget == nil)
    }
}
