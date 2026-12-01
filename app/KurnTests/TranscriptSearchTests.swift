import Foundation
import KurnCore
import Testing
@testable import Kurn

struct TranscriptSearchTests {
    private func segment(_ text: String, speaker: String = "A") -> TranscriptSegment {
        TranscriptSegment(speakerLabel: speaker, startTime: 0, endTime: 1, text: text)
    }

    @Test func matchesCJKSubstringsWithoutWordSplitting() {
        let first = segment("合成逐字稿測試")
        let second = segment("這是另一段逐字稿")
        let other = segment("別の合成テキスト")
        let results = TranscriptSearch(segments: [[first, second, other]], query: "逐字稿", speaker: nil)
        #expect(results.ids == [first.id, second.id])
    }

    @Test func mixedCaseAndRepeatedOccurrencesReturnOneHitPerSegment() {
        let first = segment("SYNTHETIC synthetic")
        let second = segment("Another Synthetic line")
        let results = TranscriptSearch(segments: [[first], [second]], query: "sYnThEtIc", speaker: nil)
        #expect(results.ids == [first.id, second.id])
    }

    @Test func trimsAndMatchesMixedWidthQueries() {
        let first = segment("ＡＢＣ synthetic")
        let second = segment("abc 合成")
        let results = TranscriptSearch(segments: [[first, second]], query: "  ａBc \n", speaker: nil)
        #expect(results.ids == [first.id, second.id])
        #expect(TranscriptSearch(segments: [[second]], query: "ＡＢＣ", speaker: nil).ids == [second.id])
    }

    @Test func blankQueriesAndUnmatchedQueriesHaveNoResults() {
        let lines = [[segment("synthetic")]]
        for query in ["", " \t\n", "unmatched"] {
            let results = TranscriptSearch(segments: lines, query: query, speaker: nil)
            #expect(results.ids.isEmpty)
            #expect(results.index(of: nil) == nil)
            #expect(results.target(from: nil, movingBy: 1) == nil)
        }
    }

    @Test func speakerFilterIntersectsTextHitsAcrossRecordingsInOrder() {
        let hidden = segment("Synthetic", speaker: "B")
        let first = segment("Synthetic")
        let unrelated = segment("Another")
        let second = segment("sYnThEtIc")
        let lines = [[hidden, first], [unrelated, second]]
        #expect(TranscriptSearch(segments: lines, query: "synthetic", speaker: "A").ids == [first.id, second.id])
        #expect(TranscriptSearch(segments: lines, query: "synthetic", speaker: "B").ids == [hidden.id])
        #expect(TranscriptSearch(segments: lines, query: "synthetic", speaker: "C").ids.isEmpty)
    }

    @Test func debouncesAndDiscardsCancelledComposingQuery() async {
        let clock = VirtualSleepClock()
        let composing = Task { await TranscriptSearch.debouncedQuery("合", clock: clock) }
        await clock.waitForWaiters(atLeast: 1)
        clock.advance(by: 0.2)
        #expect(clock.activeWaiterCount == 1)
        composing.cancel()
        #expect(await composing.value == nil)

        let final = Task { await TranscriptSearch.debouncedQuery("  合成  ", clock: clock) }
        await clock.waitForWaiters(atLeast: 1)
        clock.advance(by: 0.299)
        #expect(clock.activeWaiterCount == 1)
        clock.advance(by: 0.001)
        #expect(await final.value == "合成")
    }

    @Test func accessibilityPositionUsesTheSelectedHitAndTotal() {
        let first = segment("Synthetic")
        let second = segment("Synthetic")
        let results = TranscriptSearch(segments: [[first, second]], query: "synthetic", speaker: nil)
        let format = NSLocalizedString("transcript.search_count_accessibility", comment: "")
        #expect(results.accessibilityPosition(for: first.id) == String.localizedStringWithFormat(format, 1, 2))
        #expect(results.accessibilityPosition(for: results.target(from: first.id, movingBy: 1)) == String.localizedStringWithFormat(format, 2, 2))
        let empty = TranscriptSearch(segments: [], query: "", speaker: nil)
        #expect(empty.accessibilityPosition(for: nil) == String.localizedStringWithFormat(format, 0, 0))
    }

    @Test func navigationIsBoundedAndFallsBackToTheFirstHitIfSelectionDisappears() {
        let first = segment("Synthetic")
        let second = segment("Synthetic")
        let results = TranscriptSearch(segments: [[first, second]], query: "synthetic", speaker: nil)
        #expect(results.index(of: UUID()) == 0)
        #expect(results.index(of: second.id) == 1)
        #expect(results.target(from: first.id, movingBy: -1) == nil)
        #expect(results.target(from: first.id, movingBy: 1) == second.id)
        #expect(results.target(from: second.id, movingBy: -1) == first.id)
        #expect(results.target(from: second.id, movingBy: 1) == nil)
    }
}
