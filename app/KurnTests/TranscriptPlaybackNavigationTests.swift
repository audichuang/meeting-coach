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
        navigation.updateActiveID(timeline.activeSegmentID(at: 1))
        #expect(navigation.activeID == first.id)

        let mutations = Mutex(0)
        withObservationTracking {
            _ = navigation.activeID
        } onChange: {
            mutations.withLock { $0 += 1 }
        }
        // 0.1 s ticks inside one segment and scrolling do not invalidate active ID.
        for tick in 11..<50 {
            navigation.updateActiveID(timeline.activeSegmentID(at: Double(tick) / 10))
        }
        navigation.updateVisibleIDs([first.id, second.id])
        #expect(mutations.withLock { $0 } == 0)
        navigation.updateActiveID(timeline.activeSegmentID(at: 5))
        #expect(mutations.withLock { $0 } == 1)
        #expect(navigation.activeID == second.id)
        navigation.updateActiveID(timeline.activeSegmentID(at: 9))
        #expect(navigation.activeID == nil)
    }

    @Test func returnTargetOnlyExistsIfTheActiveLineIsOutsideTheViewport() {
        let navigation = TranscriptPlaybackNavigation()
        let first = UUID()
        let second = UUID()
        #expect(navigation.returnTarget == nil)
        navigation.updateActiveID(first)
        #expect(navigation.returnTarget == first)
        navigation.updateVisibleIDs([first, second])
        #expect(navigation.returnTarget == nil)
        navigation.updateVisibleIDs([second])
        #expect(navigation.returnTarget == first)
        navigation.updateVisibleIDs([second])
        navigation.updateActiveID(second)
        #expect(navigation.returnTarget == nil)
        navigation.updateActiveID(nil)
        #expect(navigation.returnTarget == nil)
    }
}
