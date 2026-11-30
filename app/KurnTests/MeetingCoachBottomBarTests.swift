//
//  MeetingCoachBottomBarTests.swift
//  KurnTests
//
//  Verifies that `MeetingCoachBottomBar` hides a stale suggestion card while the
//  AI is stopped or reconnecting, and states that status in the same words as
//  the expanded `MeetingCoachPanel`.
//

import Foundation
import KurnCore
import SwiftData
import Testing
@testable import Kurn

@MainActor
struct MeetingCoachBottomBarTests {

    private final class CardThenRefuseLLM: CoachLLM, @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0
        let refuseStatus: Int

        init(refuseStatus: Int) {
            self.refuseStatus = refuseStatus
        }

        func call(model: String, instructions: String, input: String, tools: [CoachTool], force: String?) async throws -> CoachCallResult {
            let index = lock.withLock { () -> Int in
                calls += 1
                return calls
            }
            if index == 1 {
                let args = #"{"short_text":"要不要先確認口徑？","reason":"數字沒對齊","evidence_start":0,"evidence_end":20,"category":"clarify"}"#
                return CoachCallResult(
                    calls: [CoachToolCall(name: "emit_suggestion", arguments: Data(args.utf8))],
                    usage: CoachTokenUsage(input: 400, cached: 0, output: 60)
                )
            }
            throw AppError.apiError(statusCode: refuseStatus, message: "refused")
        }
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<200 where !condition() {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test(arguments: [
        (402, MeetingCoachSession.StopReason.quota, "coach.status.quota"),
        (401, MeetingCoachSession.StopReason.unauthorized, "coach.status.unauthorized")
    ])
    func barHidesAStaleCardOnceTheCoachStops(
        status: Int,
        expectedReason: MeetingCoachSession.StopReason,
        expectedKey: String
    ) async throws {
        let container = TestModelContainer.make()
        let context = container.mainContext
        let meeting = Meeting(title: "Coach Dock")
        context.insert(meeting)

        let coach = MeetingCoachSession(
            meeting: meeting,
            modelContext: context,
            configuration: MeetingCoachConfiguration(userName: "測試者", budgetUSD: 10, backend: .test),
            llm: CardThenRefuseLLM(refuseStatus: status),
            elapsed: { 150 }
        )
        coach.begin(recordingID: UUID())
        coach.eventSink.yield(.connection(.live))
        coach.eventSink.yield(.final(LiveTranscriptSegment(start: 0, end: 20, text: "大家好", arrivedAt: 20)))
        await waitUntil { coach.transcriptAvailable && coach.connection == .live }

        await coach.askForCard()
        #expect(coach.currentCard != nil)
        let liveBar = MeetingCoachBarPresentation(coach: coach)
        #expect(liveBar.cardText == "要不要先確認口徑？")

        // Second ask hits HTTP 402/401 -> coach stops while the previous card remains in `currentCard`.
        await coach.askForCard()
        #expect(coach.stopReason == expectedReason)
        #expect(coach.currentCard != nil)

        let expandedStatus = MeetingCoachStatusPresentation(coach: coach)
        let stoppedBar = MeetingCoachBarPresentation(coach: coach)

        #expect(stoppedBar.cardText == nil)
        #expect(stoppedBar.status == expandedStatus)
        #expect(stoppedBar.status.text == NSLocalizedString(expectedKey, comment: ""))
        #expect(stoppedBar.status.tone == .warning)

        await coach.finish(at: 160)
    }

    @Test func barHidesTheCardWhileBudgetStoppedReconnectingOrEnded() {
        let cases: [(MeetingCoachSession.StopReason?, LiveConnectionState, String)] = [
            (.budget, .live, "coach.status.stopped"),
            (.quota, .live, "coach.status.quota"),
            (.unauthorized, .live, "coach.status.unauthorized"),
            (nil, .reconnecting, "coach.status.paused"),
            (nil, .stopped, "coach.status.ended")
        ]

        for (stopReason, connection, key) in cases {
            let status = MeetingCoachStatusPresentation(stopReason: stopReason, connection: connection)
            let bar = MeetingCoachBarPresentation(status: status, cardText: "先對齊交付範圍？")
            #expect(bar.cardText == nil)
            #expect(bar.status.text == NSLocalizedString(key, comment: ""))
            #expect(bar.status.icon == "pause.circle.fill")
            #expect(bar.status.tone == .warning)
        }
    }

    @Test func barShowsTheCardWhileLive() {
        let liveStatus = MeetingCoachStatusPresentation(stopReason: nil, connection: .live)
        #expect(MeetingCoachBarPresentation(status: liveStatus, cardText: "先對齊交付範圍？").cardText == "先對齊交付範圍？")
        #expect(MeetingCoachBarPresentation(status: liveStatus, cardText: nil).cardText == nil)
        #expect(MeetingCoachBarPresentation(status: liveStatus, cardText: "").cardText == nil)
        #expect(liveStatus.text == NSLocalizedString("coach.status.live", comment: ""))
    }
}
