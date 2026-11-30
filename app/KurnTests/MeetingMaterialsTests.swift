//
//  MeetingMaterialsTests.swift
//  KurnTests
//

import Foundation
import Testing
@testable import Kurn

struct MeetingMaterialsTests {
    @Test func entriesListOnlyNonZeroKindsInFixedOrder() {
        let summary = MaterialsSummary(highlights: 3, photos: 0, paperNotes: 2, documents: 1)
        #expect(summary.entries.map(\.kind) == [.highlights, .paperNotes, .documents])
        #expect(summary.entries.map(\.count) == [3, 2, 1])
        #expect(MaterialsSummary().entries.isEmpty)
    }

    @Test func uniqueInitialStaysASingleLetter() {
        let all = [("a", "Alice"), ("b", "Bob")]
        #expect(SpeakerBadge.text(for: "Alice", label: "a", among: all) == "A")
    }

    @Test func sameInitialUsesTrailingNumber() {
        let all = [("s1", "Speaker 1"), ("s2", "Speaker 2"), ("s10", "Speaker 10")]
        #expect(SpeakerBadge.text(for: "Speaker 1", label: "s1", among: all) == "S1")
        #expect(SpeakerBadge.text(for: "Speaker 2", label: "s2", among: all) == "S2")
        #expect(SpeakerBadge.text(for: "Speaker 10", label: "s10", among: all) == "S10")
    }

    @Test func sameInitialWithoutNumberUsesPosition() {
        let all = [("x", "Sam"), ("y", "Sara")]
        #expect(SpeakerBadge.text(for: "Sam", label: "x", among: all) == "S1")
        #expect(SpeakerBadge.text(for: "Sara", label: "y", among: all) == "S2")
    }

    @Test func compactDisplayIsShortAndNotEmpty() {
        let value = Date(timeIntervalSince1970: 1_700_000_000).compactDisplay
        #expect(!value.isEmpty)
        #expect(value.count < Date(timeIntervalSince1970: 1_700_000_000).meetingDisplay.count)
    }
}
