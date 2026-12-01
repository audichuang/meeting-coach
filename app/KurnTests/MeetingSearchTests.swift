//
//  MeetingSearchTests.swift
//  KurnTests
//
//  Verifies `Meeting.matches(search:)` looks beyond the title into notes and
//  the decoded transcript segments — the behavior the meetings list relies on for
//  full-text search across recordings.
//

import Foundation
import KurnCore
import SwiftData
import Testing
@testable import Kurn

@MainActor
struct MeetingSearchTests {

    private func makeMeeting(
        title: String = "Standup",
        notes: String = "",
        transcriptSegments: [TranscriptSegment] = []
    ) -> Meeting {
        let context = ModelContext(TestModelContainer.make())
        let meeting = Meeting(title: title, notes: notes)
        context.insert(meeting)
        let recording = Recording(meeting: meeting, fileName: "r.m4a", duration: 30)
        context.insert(recording)
        if !transcriptSegments.isEmpty {
            let transcript = Transcript(recording: recording, segments: transcriptSegments)
            context.insert(transcript)
        }
        return meeting
    }

    @Test func emptyNeedleAlwaysMatches() {
        let meeting = makeMeeting()
        #expect(meeting.matches(search: "") == true)
    }

    @Test func matchesTitleCaseInsensitive() {
        let meeting = makeMeeting(title: "Quarterly Planning")
        #expect(meeting.matches(search: "PLANNING") == true)
        #expect(meeting.matches(search: "absent") == false)
    }

    @Test func matchesAITitle() {
        let meeting = makeMeeting(title: "Untitled")
        meeting.aiTitle = "Budget review"
        #expect(meeting.matches(search: "budget") == true)
    }

    @Test func matchesNotesContent() {
        let meeting = makeMeeting(title: "Standup", notes: "Discuss the iceberg risk")
        #expect(meeting.matches(search: "iceberg") == true)
    }

    @Test func matchesWordInsideTranscriptSegment() {
        let segments = [
            TranscriptSegment(speakerLabel: "Speaker 1", startTime: 0, endTime: 5, text: "Hello team"),
            TranscriptSegment(speakerLabel: "Speaker 2", startTime: 5, endTime: 10, text: "Let us discuss the roadmap")
        ]
        let meeting = makeMeeting(title: "Standup", transcriptSegments: segments)
        // "roadmap" only appears inside the transcript — neither title nor notes.
        #expect(meeting.matches(search: "roadmap") == true)
    }

    @Test func matchesSpeakerLabelAndTextAsDisplayed() {
        let meeting = makeMeeting(transcriptSegments: [
            TranscriptSegment(speakerLabel: "Speaker 2", startTime: 0, endTime: 5, text: "Budget review")
        ])
        #expect(meeting.matches(search: "speaker 2: BUDGET"))
        #expect(!meeting.matches(search: "speaker 1: budget"))
    }

    @Test func failsWhenNeedleAppearsNowhere() {
        let segments = [
            TranscriptSegment(speakerLabel: "Speaker 1", startTime: 0, endTime: 5, text: "Hello team")
        ]
        let meeting = makeMeeting(title: "Standup", notes: "Weekly sync", transcriptSegments: segments)
        #expect(meeting.matches(search: "deadline") == false)
    }

    @Test func chineseAndCaseInsensitiveMatchingWithinSegments() {
        let segments = [
            TranscriptSegment(speakerLabel: "Speaker 1", startTime: 0, endTime: 5, text: "第一段測試文字"),
            TranscriptSegment(speakerLabel: "Speaker 2", startTime: 5, endTime: 10, text: "測試項目 ALPHA")
        ]
        let meeting = makeMeeting(transcriptSegments: segments)
        #expect(meeting.matches(search: "測試項目"))
        #expect(meeting.matches(search: "alpha"))
        #expect(meeting.matches(search: "speaker 2"))
        #expect(!meeting.matches(search: "測試專案"))
        #expect(!meeting.matches(search: "文字\nSpeaker 2: 測試"))
    }

    @Test func matchesLastSegmentOfLongTranscript() {
        let segments = (0..<1500).map { index in
            TranscriptSegment(
                speakerLabel: "Speaker 1",
                startTime: Double(index),
                endTime: Double(index + 1),
                text: index == 1499 ? "Unique closing phrase" : "Synthetic filler"
            )
        }
        let meeting = makeMeeting(transcriptSegments: segments)
        #expect(meeting.matches(search: "closing phrase"))
        #expect(!meeting.matches(search: "not recorded"))
    }

    @Test func searchesAllRecordingsAndSkipsMissingTranscripts() {
        let context = ModelContext(TestModelContainer.make())
        let meeting = Meeting(title: "Synthetic meeting")
        context.insert(meeting)
        context.insert(Recording(meeting: meeting, fileName: "empty.m4a", duration: 1))
        let first = Recording(meeting: meeting, fileName: "first.m4a", duration: 5)
        context.insert(first)
        context.insert(Transcript(recording: first, segments: [
            TranscriptSegment(speakerLabel: "Speaker 1", startTime: 0, endTime: 5, text: "Sample one")
        ]))
        let second = Recording(meeting: meeting, fileName: "second.m4a", duration: 5)
        context.insert(second)
        context.insert(Transcript(recording: second, segments: [
            TranscriptSegment(speakerLabel: "Speaker 2", startTime: 0, endTime: 5, text: "Sample two")
        ]))
        #expect(meeting.matches(search: "sample ONE"))
        #expect(meeting.matches(search: "sample TWO"))
        #expect(!meeting.matches(search: "sample three"))
    }
}
