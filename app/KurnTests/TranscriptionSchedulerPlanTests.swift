//
//  TranscriptionSchedulerPlanTests.swift
//  KurnTests
//
//  The decisions `TranscriptionScheduler`'s BGTaskScheduler adapter acts on:
//  what request to submit for the waiting work, whether an opened window may
//  run, and the resume pass that re-arms the scheduler while a backlog
//  remains — all without `BGTaskScheduler`, which rejects a test host.
//

import Foundation
import KurnCore
import SwiftData
import Testing
@testable import Kurn

@MainActor
struct TranscriptionSchedulerPlanTests {

    private static func backgroundCapableSettings() -> AppSettings {
        let settings = MeetingFixtures.isolatedSettings()
        settings.transcriptionEngine = .appleSpeech
        settings.vadEngine = .energyThreshold
        settings.diarizationEngine = .heuristic
        settings.languageDetectionEngine = .byTranscriber
        return settings
    }

    @discardableResult
    private static func recording(
        in context: ModelContext,
        status: TranscriptionStatus = .pending,
        mode: TranscriptionMode = .onDevice
    ) -> Recording {
        let meeting = Meeting(title: "M")
        context.insert(meeting)
        let recording = Recording(
            meeting: meeting,
            fileName: "\(UUID()).m4a",
            duration: 30,
            transcriptionStatus: status,
            transcriptionMode: mode
        )
        context.insert(recording)
        return recording
    }

    // MARK: - Submission plan

    @Test func onDeviceBacklogIsSubmittedWithoutRequiringTheNetwork() {
        let container = TestModelContainer.make()
        Self.recording(in: container.mainContext, mode: .whisperAPI)
        Self.recording(in: container.mainContext, status: .inProgress)

        let plan = TranscriptionScheduler.submissionPlan(
            for: TranscriptionCoordinator(modelContext: container.mainContext, appSettings: Self.backgroundCapableSettings())
        )

        #expect(plan == TranscriptionScheduler.SubmissionPlan(pendingCount: 2, requiresNetworkConnectivity: false))
    }

    @Test func cloudRouteRequiresTheNetworkRegardlessOfThePreviousMode() {
        let container = TestModelContainer.make()
        Self.recording(in: container.mainContext)
        let settings = Self.backgroundCapableSettings()
        settings.transcriptionEngine = .whisperAPI
        let coordinator = TranscriptionCoordinator(modelContext: container.mainContext, appSettings: settings)
        #expect(TranscriptionScheduler.submissionPlan(for: coordinator)?.requiresNetworkConnectivity == true)
    }

    @Test func onlyTheCoachRouteCanBypassLocalASRAndItStillNeedsForegroundDiarization() async throws {
        let container = TestModelContainer.make()
        let context = container.mainContext
        let local = Self.recording(in: context)
        let coach = Self.recording(in: context)
        context.insert(CoachRecord(meeting: try #require(coach.meeting), recordingID: coach.id, userName: "Tester"))
        try context.save()
        let settings = Self.backgroundCapableSettings()
        settings.transcriptionEngine = .whisperCpp
        var attempted: [UUID] = []
        let coordinator = TranscriptionCoordinator(
            modelContext: context, appSettings: settings,
            prepareAudio: { attempted.append($0.id); throw CancellationError() }
        )
        #expect(TranscriptionScheduler.submissionPlan(for: coordinator) == .init(pendingCount: 1, requiresNetworkConnectivity: true))
        let runner = BackgroundTranscriptionRunner { _ in }
        #expect(await runner.run(coordinator) == 1)
        #expect(attempted == [coach.id])
        #expect(local.automaticResumeAttempts == 0)
        settings.diarizationEngine = .fluidAudio
        #expect(TranscriptionScheduler.submissionPlan(for: coordinator) == nil)
        #expect(await runner.run(coordinator) == 0)
        #expect(attempted == [coach.id])
    }

    @Test func nothingIsSubmittedWithoutWorkOrForACoreMLPipeline() {
        let empty = TestModelContainer.make()
        #expect(TranscriptionScheduler.submissionPlan(
            for: TranscriptionCoordinator(modelContext: empty.mainContext, appSettings: Self.backgroundCapableSettings())
        ) == nil)

        let busy = TestModelContainer.make()
        Self.recording(in: busy.mainContext)
        let settings = Self.backgroundCapableSettings()
        settings.diarizationEngine = .fluidAudio
        #expect(TranscriptionScheduler.submissionPlan(for: TranscriptionCoordinator(modelContext: busy.mainContext, appSettings: settings)) == nil)
    }

    // MARK: - Window start

    @Test func aLockedDeviceDefersWithoutAskingForTheStore() {
        var asked = false
        let start = TranscriptionScheduler.windowStart(protectedDataAvailable: false) {
            asked = true
            return nil
        }
        guard case .deferWhileLocked = start else {
            Issue.record("expected a locked device to defer")
            return
        }
        #expect(!asked)
    }

    @Test func anUnopenedStoreDefersAndAnOpenOneRuns() {
        guard case .deferUntilStoreReady = TranscriptionScheduler.windowStart(
            protectedDataAvailable: true, context: { nil }
        ) else {
            Issue.record("expected a missing store to defer")
            return
        }

        let container = TestModelContainer.make()
        let context = TranscriptionCoordinator(modelContext: container.mainContext, appSettings: Self.backgroundCapableSettings())
        guard case .run(let running) = TranscriptionScheduler.windowStart(
            protectedDataAvailable: true, context: { context }
        ) else {
            Issue.record("expected an open store to run")
            return
        }
        #expect(running === context)
    }

    @Test(arguments: [true, false])
    func backgroundWindowOwnsOnlyItsOwnRuns(expire: Bool) async throws {
        let container = TestModelContainer.make()
        let background = Self.recording(in: container.mainContext)
        let foreground = Self.recording(in: container.mainContext, status: .none)
        let coordinator = TranscriptionCoordinator(
            modelContext: container.mainContext, appSettings: Self.backgroundCapableSettings(),
            // Held until cancelled: finishing would go on to the system speech permission prompt.
            prepareAudio: { _ in try await Task.sleep(for: .seconds(86_400)) }
        )
        let manual = try #require(coordinator.startTranscription(foreground, trigger: .manual))
        let runner = BackgroundTranscriptionRunner { _ in }
        var finished = false
        let pass = Task {
            _ = await runner.run(coordinator)
            finished = true
        }
        while !coordinator.isTranscribing(background) { await Task.yield() }
        let resumed = try #require(coordinator.transcriptionTasks[background.id])
        if expire {
            runner.pause()
        } else {
            resumed.cancel()
        }
        await resumed.value
        for _ in 0..<100 where !finished { try await Task.sleep(for: .milliseconds(5)) }
        #expect(finished)
        #expect(resumed.isCancelled)
        #expect(!manual.isCancelled)
        manual.cancel()
        await manual.value
        await pass.value
    }

    // MARK: - Resume pass

    @Test func aPassWithNothingLeftDoesNotReschedule() async {
        let container = TestModelContainer.make()
        let context = TranscriptionCoordinator(modelContext: container.mainContext, appSettings: Self.backgroundCapableSettings())
        var rescheduled = 0
        let runner = BackgroundTranscriptionRunner { _ in rescheduled += 1 }

        let remaining = await runner.run(context)

        #expect(remaining == 0)
        #expect(rescheduled == 0)
    }

    @Test func aRemainingBacklogIsCountedAndRescheduled() async {
        let container = TestModelContainer.make()
        Self.recording(in: container.mainContext)
        Self.recording(in: container.mainContext, status: .done)
        let context = TranscriptionCoordinator(
            modelContext: container.mainContext, appSettings: Self.backgroundCapableSettings(),
            prepareAudio: { _ in throw CancellationError() }
        )
        var rescheduled = 0
        let runner = BackgroundTranscriptionRunner { _ in rescheduled += 1 }

        runner.pause()
        let remaining = await runner.run(context)

        #expect(remaining == 1)
        #expect(rescheduled == 1)
    }
}
