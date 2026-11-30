//
//  MeetingCoachRecapQueueTests.swift
//  KurnTests
//
//  The coach recap queue across a process death and a recording delete: a recap the
//  process died before finishing reruns at launch (at most three times), and deleting a
//  recording reruns a running recap on the transcripts left without dropping queued ones.
//

import Foundation
import KurnCore
import SwiftData
import Testing
@testable import Kurn

@MainActor
@Suite("Coach recap queue", .serialized)
struct MeetingCoachRecapQueueTests {
    private func insertTranscript(_ text: String, on recording: Recording, in context: ModelContext) {
        let transcript = Transcript(
            recording: recording,
            segments: [TranscriptSegment(speakerLabel: "Speaker 1", startTime: 0, endTime: 5, text: text)],
            language: "zh"
        )
        context.insert(transcript)
        recording.transcript = transcript
        recording.transcriptionStatus = .done
    }

    private func awaitAllSummaries(_ summaries: SummaryViewModel) async {
        while let task = summaries.summaryTask {
            await task.value
        }
    }

    @Test func coachRecapRunningWhenTheProcessDiedRunsAgainAtNextLaunch() async throws {
        let container = TestModelContainer.make()
        let context = container.mainContext
        let defaults = try #require(UserDefaults(suiteName: "MeetingCoachFollowUpTests-\(UUID().uuidString)"))
        let meeting = Meeting(title: "Meeting X")
        context.insert(meeting)
        let recording = Recording(meeting: meeting, fileName: "x.m4a", duration: 60, transcriptionStatus: .done)
        context.insert(recording)
        let record = CoachRecord(meeting: meeting, recordingID: recording.id, userName: "Tester")
        context.insert(record)
        insertTranscript("meeting X formal transcript", on: recording, in: context)
        try context.save()

        // The first process is still writing the recap when it dies.
        let gatedLLM = GatedSummaryLLM()
        let first = SummaryViewModel(modelContext: context, pendingCoachDefaults: defaults)
        MeetingCoachFollowUp.finishAfterTranscript(
            meeting: meeting, recording: recording, summaries: first, resolveSummaryProvider: { _, _ in gatedLLM }
        )
        for _ in 0..<2_000 where gatedLLM.callCount == 0 {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(first.pendingCoachSummaryMeetingIDs == [meeting.id])

        let coachLLM = ScriptedLLMProvider(provider: .meetingCoach)
        let relaunched = SummaryViewModel(modelContext: context, pendingCoachDefaults: defaults)
        MeetingCoachFollowUp.resumePendingSummaries(summaries: relaunched, resolveSummaryProvider: { _, _ in coachLLM })
        await awaitAllSummaries(relaunched)

        #expect(coachLLM.summarizeCalls.count == 1)
        #expect(meeting.summaries.count == 1)
        #expect(relaunched.pendingCoachSummaryMeetingIDs.isEmpty)
        // Resuming the recap does not bill the formal transcript a second time.
        #expect(abs(record.costUSD - CoachPricing.transcribePerMinute) < 1e-9)

        first.cancelAllSummaries()
        gatedLLM.release()
        await awaitAllSummaries(first)
    }

    @Test func recapKilledOnEveryLaunchStopsBeingRestarted() async throws {
        let container = TestModelContainer.make()
        let context = container.mainContext
        let defaults = try #require(UserDefaults(suiteName: "MeetingCoachFollowUpTests-\(UUID().uuidString)"))
        let meeting = Meeting(title: "Killed every time")
        context.insert(meeting)
        let recording = Recording(meeting: meeting, fileName: "k.m4a", duration: 60, transcriptionStatus: .done)
        context.insert(recording)
        insertTranscript("transcript", on: recording, in: context)
        try context.save()
        defaults.set([meeting.id.uuidString], forKey: SummaryViewModel.pendingCoachSummariesKey)

        // Each launch restarts the recap and the process dies again before it ends.
        let gated = GatedSummaryLLM()
        var launches: [SummaryViewModel] = []
        for _ in 0...SummaryViewModel.maxCoachSummaryResumes {
            let launch = SummaryViewModel(modelContext: context, pendingCoachDefaults: defaults)
            MeetingCoachFollowUp.resumePendingSummaries(summaries: launch, resolveSummaryProvider: { _, _ in gated })
            launches.append(launch)
        }

        #expect(launches.prefix(SummaryViewModel.maxCoachSummaryResumes).allSatisfy { $0.isSummarizing })
        #expect(launches.last?.isSummarizing == false)
        #expect(launches.last?.pendingCoachSummaryMeetingIDs.isEmpty == true)

        for launch in launches { launch.cancelSummary() }
        gated.release()
        for launch in launches { await awaitAllSummaries(launch) }
    }

    @Test func deletingARecordingRerunsTheRunningCoachRecapOnTheTranscriptsLeft() async throws {
        let container = TestModelContainer.make()
        let context = container.mainContext
        let defaults = try #require(UserDefaults(suiteName: "MeetingCoachFollowUpTests-\(UUID().uuidString)"))
        let summaries = SummaryViewModel(modelContext: context, pendingCoachDefaults: defaults)
        let library = MeetingLibrary(
            context: context,
            onRecordingsDeleted: { _, meetingIDs in summaries.restartSummaries(afterRecordingDeletedIn: meetingIDs) }
        )
        let meeting = Meeting(title: "Two segments")
        context.insert(meeting)
        let removed = Recording(meeting: meeting, fileName: "removed.m4a", duration: 30, transcriptionStatus: .done)
        let kept = Recording(meeting: meeting, fileName: "kept.m4a", duration: 30, transcriptionStatus: .done)
        context.insert(removed)
        context.insert(kept)
        insertTranscript("removed segment", on: removed, in: context)
        insertTranscript("kept segment", on: kept, in: context)
        context.insert(CoachRecord(meeting: meeting, recordingID: kept.id, userName: "Tester"))
        try context.save()

        let gated = GatedSummaryLLM()
        MeetingCoachFollowUp.finishAfterTranscript(
            meeting: meeting, recording: kept, summaries: summaries, resolveSummaryProvider: { _, _ in gated }
        )
        for _ in 0..<2_000 where gated.callCount == 0 {
            try? await Task.sleep(for: .milliseconds(5))
        }

        try library.deleteRecording(removed)
        await awaitAllSummaries(summaries)

        #expect(gated.callCount == 2)
        #expect(meeting.summaries.count == 1)
        #expect(summaries.pendingCoachSummaryMeetingIDs.isEmpty)
    }

    @Test func deletingARecordingKeepsAQueuedCoachRecap() async throws {
        let container = TestModelContainer.make()
        let context = container.mainContext
        let defaults = try #require(UserDefaults(suiteName: "MeetingCoachFollowUpTests-\(UUID().uuidString)"))
        let summaries = SummaryViewModel(modelContext: context, pendingCoachDefaults: defaults)
        let library = MeetingLibrary(
            context: context,
            onRecordingsDeleted: { _, meetingIDs in summaries.restartSummaries(afterRecordingDeletedIn: meetingIDs) }
        )
        let busy = Meeting(title: "Busy")
        context.insert(busy)
        let busyRecording = Recording(meeting: busy, fileName: "busy.m4a", duration: 30, transcriptionStatus: .done)
        context.insert(busyRecording)
        insertTranscript("busy transcript", on: busyRecording, in: context)
        let meeting = Meeting(title: "Queued")
        context.insert(meeting)
        let removed = Recording(meeting: meeting, fileName: "removed.m4a", duration: 30, transcriptionStatus: .done)
        let kept = Recording(meeting: meeting, fileName: "kept.m4a", duration: 30, transcriptionStatus: .done)
        context.insert(removed)
        context.insert(kept)
        insertTranscript("removed segment", on: removed, in: context)
        insertTranscript("kept segment", on: kept, in: context)
        try context.save()

        let gated = GatedSummaryLLM()
        summaries.startSummary(for: busy, provider: .openAI, model: "gpt-4o", template: .general, resolveProvider: { _, _ in gated })
        for _ in 0..<2_000 where gated.callCount == 0 {
            try? await Task.sleep(for: .milliseconds(5))
        }
        let coachLLM = ScriptedLLMProvider(provider: .meetingCoach)
        MeetingCoachFollowUp.finishAfterTranscript(
            meeting: meeting, recording: kept, summaries: summaries, resolveSummaryProvider: { _, _ in coachLLM }
        )

        try library.deleteRecording(removed)
        gated.release()
        await awaitAllSummaries(summaries)

        #expect(coachLLM.summarizeCalls.count == 1)
        #expect(coachLLM.summarizeCalls.first?.userPrompt.contains("removed segment") == false)
        #expect(meeting.summaries.count == 1)
    }

    @Test func resumeForgetsRecapsWhoseMeetingIsGone() throws {
        let container = TestModelContainer.make()
        let defaults = try #require(UserDefaults(suiteName: "MeetingCoachFollowUpTests-\(UUID().uuidString)"))
        defaults.set([UUID().uuidString], forKey: SummaryViewModel.pendingCoachSummariesKey)
        let summaries = SummaryViewModel(modelContext: container.mainContext, pendingCoachDefaults: defaults)

        MeetingCoachFollowUp.resumePendingSummaries(summaries: summaries)

        #expect(summaries.pendingCoachSummaryMeetingIDs.isEmpty)
        #expect(!summaries.isSummarizing)
    }
}
