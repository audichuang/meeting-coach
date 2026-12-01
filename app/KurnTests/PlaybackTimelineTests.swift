//
//  PlaybackTimelineTests.swift
//  KurnTests
//

import Foundation
import KurnCore
import Testing
@testable import Kurn

struct PlaybackTimelineTests {

    private func timeline(_ spans: [(TimeInterval, TimeInterval)], duration: TimeInterval = 100) -> PlaybackTimeline {
        PlaybackTimeline(
            segments: spans.map { TranscriptSegment(speakerLabel: "A", startTime: $0.0, endTime: $0.1, text: "x") },
            highlightTimes: [],
            photoTimes: [],
            duration: duration
        )
    }

    @Test func activeIndexFindsTheSegmentPlayingAndNothingInGaps() {
        let line = timeline([(0, 5), (5, 9), (12, 20)])
        #expect(line.activeIndex(at: 0) == 0)
        #expect(line.activeIndex(at: 4.99) == 0)
        #expect(line.activeIndex(at: 5) == 1)
        #expect(line.activeIndex(at: 10) == nil)
        #expect(line.activeIndex(at: 12) == 2)
        #expect(line.activeIndex(at: 25) == nil)
        #expect(line.activeIndex(at: -1) == nil)
        #expect(timeline([]).activeIndex(at: 3) == nil)
    }

    @Test func highlightFindsEarlierOverlappingSegmentAfterShorterOneEnds() {
        let line = timeline([(0, 30), (10, 12), (19, 21)])
        #expect(line.activeSegmentID(at: 11) == line.segments[1].id)
        #expect(line.activeSegmentID(at: 13) == line.segments[0].id)
        #expect(line.activeSegmentID(at: 21) == line.segments[0].id)
        #expect(line.activeSegmentID(at: 30) == nil)
        #expect(line.activeSegmentID(at: 90) == nil)
        let legacy = timeline([(0, 100)], duration: 120)
        #expect(legacy.activeSegmentID(at: 80) == legacy.segments[0].id)
    }

    @Test func scrubPreviewKeepsTheLastStartedLineThroughAPause() {
        let line = timeline([(0, 5), (5, 9), (12, 20)])
        #expect(line.lastIndex(startingAtOrBefore: 10) == 1)
        #expect(line.lastIndex(startingAtOrBefore: 99) == 2)
        #expect(line.lastIndex(startingAtOrBefore: -1) == nil)
    }

    @Test func activeIndexScalesToATwoHourTranscript() {
        let spans = (0..<1500).map { (Double($0) * 4.8, Double($0 + 1) * 4.8) }
        let line = timeline(spans, duration: 7200)
        #expect(line.activeIndex(at: 3600) == 750)
        #expect(line.activeIndex(at: 7199) == 1499)
    }

    @Test func markersMergeWithinABucketAndDropOutOfRangeTimes() {
        let markers = PlaybackTimeline.aggregate([10, 11, 12, 55, -1, 150], kind: .highlight, duration: 100, buckets: 10)
        #expect(markers.count == 2)
        #expect(markers[0] == .init(kind: .highlight, fraction: 0.15, time: 10, count: 3))
        #expect(markers[1] == .init(kind: .highlight, fraction: 0.55, time: 55, count: 1))
        #expect(PlaybackTimeline.aggregate([100], kind: .photo, duration: 100, buckets: 4).first?.fraction == 0.875)
        #expect(PlaybackTimeline.aggregate([1], kind: .photo, duration: 0, buckets: 4).isEmpty)
    }

    @Test func markersKeepKindsApart() {
        let line = PlaybackTimeline(segments: [], highlightTimes: [10], photoTimes: [10], duration: 100)
        #expect(line.markers(buckets: 10).map(\.kind) == [.highlight, .photo])
    }

    @Test func remainingTimeIsNegativeAndClamped() {
        #expect(PlaybackTimeline.remainingDisplay(currentTime: 30, duration: 90) == "-1:00")
        #expect(PlaybackTimeline.remainingDisplay(currentTime: 0, duration: 7200) == "-2:00:00")
        #expect(PlaybackTimeline.remainingDisplay(currentTime: 120, duration: 90) == "-0:00")
    }
}
