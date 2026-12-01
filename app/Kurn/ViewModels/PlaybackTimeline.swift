//
//  PlaybackTimeline.swift
//  Kurn
//
//  The loaded recording's transcript and markers as the player needs them:
//  which line is playing (a binary search, cheap enough for the 0.1 s tick
//  over a two-hour transcript), which line a scrub position lands on, and the
//  highlight/photo marks bucketed to the track's width.
//

import Foundation
import KurnCore

struct TranscriptPlaybackPosition: Equatable {
    let activeID: UUID?
    let anchorID: UUID?
}

struct PlaybackTimeline: Equatable {
    /// Fusion caps segments at 30 seconds; allow the integrity gate's timing slack.
    private static let highlightLookback = TranscriptFusion.defaultMaxSegmentDuration + TranscriptIntegrityGate.boundsSlack

    /// Time-ordered, as stored.
    let segments: [TranscriptSegment]
    let highlightTimes: [TimeInterval]
    let photoTimes: [TimeInterval]
    let duration: TimeInterval

    struct Marker: Equatable {
        enum MarkerKind: Equatable { case highlight, photo }
        let kind: MarkerKind
        /// 0…1 along the track: the bucket's centre.
        let fraction: Double
        /// The earliest mark in the bucket, where a tap would seek.
        let time: TimeInterval
        let count: Int
    }

    /// The segment playing at `time`, or nil in a silence between segments
    /// and past the end: a gap must not pretend some line is being spoken.
    func activeIndex(at time: TimeInterval) -> Int? {
        guard let index = lastIndex(startingAtOrBefore: time) else { return nil }
        return time < segments[index].endTime ? index : nil
    }

    /// Unlike the scrub preview, the transcript must recover a longer,
    /// overlapping segment after the most recently started one has ended.
    func activeSegmentID(at time: TimeInterval) -> UUID? {
        guard let last = lastIndex(startingAtOrBefore: time) else { return nil }
        // Preserve the direct hit even for a legacy segment longer than the
        // current fusion cap; only the overlap recovery needs a scan bound.
        if time < segments[last].endTime { return segments[last].id }
        for index in stride(from: last - 1, through: 0, by: -1) {
            let segment = segments[index]
            if segment.startTime < time - Self.highlightLookback { break }
            if segment.startTime <= time, time < segment.endTime { return segment.id }
        }
        return nil
    }

    /// Keep the playback location navigable through silence, without claiming
    /// that a line is being spoken. Nil time represents an unloaded recording.
    func transcriptPosition(at time: TimeInterval?) -> TranscriptPlaybackPosition {
        guard let time else { return .init(activeID: nil, anchorID: nil) }
        let activeID = activeSegmentID(at: time)
        let anchorID = activeID ?? lastIndex(startingAtOrBefore: time).map { segments[$0].id } ?? segments.first?.id
        return .init(activeID: activeID, anchorID: anchorID)
    }

    /// The last segment that started by `time` — the line a scrub preview
    /// shows, even in a pause after it.
    func lastIndex(startingAtOrBefore time: TimeInterval) -> Int? {
        var low = 0
        var high = segments.count
        while low < high {
            let mid = (low + high) / 2
            if segments[mid].startTime <= time { low = mid + 1 } else { high = mid }
        }
        return low > 0 ? low - 1 : nil
    }

    /// Highlights and photos merged per kind into `buckets` equal slices of the
    /// track, so two hours of marks on a phone-width bar stay legible. Marks
    /// outside the playable duration are dropped.
    func markers(buckets: Int) -> [Marker] {
        Self.aggregate(highlightTimes, kind: .highlight, duration: duration, buckets: buckets)
            + Self.aggregate(photoTimes, kind: .photo, duration: duration, buckets: buckets)
    }

    static func aggregate(_ times: [TimeInterval], kind: Marker.MarkerKind, duration: TimeInterval, buckets: Int) -> [Marker] {
        guard duration > 0, buckets > 0 else { return [] }
        var grouped: [Int: (time: TimeInterval, count: Int)] = [:]
        for time in times where time >= 0 && time <= duration {
            let bucket = min(Int(time / duration * Double(buckets)), buckets - 1)
            let current = grouped[bucket]
            grouped[bucket] = (min(current?.time ?? time, time), (current?.count ?? 0) + 1)
        }
        return grouped.keys.sorted().map { bucket in
            let entry = grouped[bucket]!
            return Marker(kind: kind, fraction: (Double(bucket) + 0.5) / Double(buckets), time: entry.time, count: entry.count)
        }
    }

    /// "-1:02:14" style time left, never negative.
    static func remainingDisplay(currentTime: TimeInterval, duration: TimeInterval) -> String {
        "-" + max(duration - max(currentTime, 0), 0).clockDisplay
    }
}
