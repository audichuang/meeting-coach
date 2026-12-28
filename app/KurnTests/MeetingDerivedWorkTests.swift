import Foundation
import KurnCore
import SwiftData
import Testing
@testable import Kurn

extension RecordingsDirectorySuite {
    @MainActor
    struct MeetingDerivedWorkTests {
        /// Simulates the last file move winning a race with cancellation.
        private actor DelayedRenderer: PlaybackEnhancementRendering {
            private var releaseRender: CheckedContinuation<Void, Never>?
            private var started: CheckedContinuation<Void, Never>?
            private(set) var cancelled = false
            private(set) var installed = false

            func waitForStart() async {
                if releaseRender != nil { return }
                await withCheckedContinuation { started = $0 }
            }

            func release() { releaseRender?.resume() }

            func render(fileName: String, onProgress: (@Sendable (Double) -> Void)?) async throws -> Int64 {
                await withCheckedContinuation {
                    releaseRender = $0
                    started?.resume()
                }
                cancelled = Task.isCancelled
                try AudioFileStore.ensureEnhancedDirectory()
                try Data([1, 2, 3]).write(to: AudioFileStore.enhancedURL(fileName: fileName))
                installed = true
                return 3
            }
        }

        @Test(arguments: [false, true])
        func deletingMeetingCancelsEnhancementAndDiscardsLateOutput(bulk: Bool) async throws {
            let container = TestModelContainer.make()
            let renderer = DelayedRenderer()
            let environment = AppComposition.makeEnvironment(
                container: container, settings: MeetingFixtures.isolatedSettings(), enhancementRenderer: renderer
            )
            let meeting = MeetingFixtures.transcribed("Test", in: container.mainContext)
            let recording = try #require(meeting.recordings.first)
            let name = recording.fileName
            defer { AudioFileStore.delete(fileName: name) }
            environment.playbackEnhancement.ensureEnhancedAudio(for: recording)
            await renderer.waitForStart()
            if bulk {
                try environment.meetingLibrary.deleteMeetings([meeting])
            } else {
                try environment.meetingLibrary.deleteMeeting(meeting)
            }
            await renderer.release()
            await environment.playbackEnhancement.waitUntilIdle()
            #expect(await renderer.cancelled)
            #expect(await renderer.installed)
            #expect(!AudioFileStore.hasEnhancedAudio(fileName: name))
        }

        @Test func eraseWaitsForBothSummaryAndTranslation() async throws {
            let container = TestModelContainer.make()
            let context = container.mainContext
            let meeting = MeetingFixtures.transcribed("Test", in: context)
            let source = Summary(
                meeting: meeting, sections: [SummarySection(title: "Notes", items: ["One"])],
                templateName: "Test", provider: .openAI, model: "synthetic"
            )
            context.insert(source)
            let summary = GatedSummaryLLM()
            let translation = GatedSummaryLLM()
            let summaries = SummaryViewModel(
                modelContext: context,
                summaryService: SummaryService(resolveProvider: { _, _ in translation }),
                pendingCoachDefaults: try #require(UserDefaults(suiteName: "MeetingDerivedWorkTests.\(UUID())"))
            )
            let work = MeetingDerivedWork(
                summaries: summaries,
                transcription: TranscriptionCoordinator(modelContext: context),
                enhancement: PlaybackEnhancementViewModel(modelContext: context),
                chats: MeetingChatStore(modelContext: context),
                erase: { context in
                    let state = summaries.state(for: meeting.id)
                    #expect(state.generation == nil)
                    #expect(state.translationTarget == nil)
                    #expect(meeting.summaries.count == 1)
                    return try LibraryEraser.eraseAll(context: context, removeFiles: { 0 })
                }
            )
            summaries.startSummary(
                for: meeting, provider: .openAI, model: "synthetic", template: .general, resolveProvider: { _, _ in summary }
            )
            summaries.startTranslateSummary(source: source, meeting: meeting, targetLanguage: .spanish, provider: .openAI, model: "synthetic")
            for _ in 0..<2_000 where summary.callCount == 0 || translation.callCount == 0 {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(summary.callCount == 1)
            #expect(translation.callCount == 1)
            let residual = try await work.eraseAll()
            #expect(residual == 0)
            #expect(try context.fetchCount(FetchDescriptor<Summary>()) == 0)
        }

        @Test func eraseWaitsForTheLastFileMoveAndPreventsNewWork() async throws {
            let container = TestModelContainer.make()
            let context = container.mainContext
            let renderer = DelayedRenderer()
            let meeting = MeetingFixtures.transcribed("Test", in: context)
            let recording = try #require(meeting.recordings.first)
            let name = recording.fileName
            defer { AudioFileStore.delete(fileName: name) }
            var erased = false
            let environment = AppComposition.makeEnvironment(
                container: container, settings: MeetingFixtures.isolatedSettings(), enhancementRenderer: renderer,
                eraseLibrary: { context in
                    try LibraryEraser.eraseAll(context: context) {
                        erased = true
                        AudioFileStore.delete(fileName: name)
                        return 0
                    }
                }
            )
            let work = environment.derivedWork
            environment.playbackEnhancement.ensureEnhancedAudio(for: recording)
            await renderer.waitForStart()
            let erase = Task { try await work.eraseAll() }
            while !work.isErasing && !erased { await Task.yield() }
            #expect(!erased)
            #expect(try context.fetchCount(FetchDescriptor<Meeting>()) == 1)
            #expect(environment.transcription.startTranscription(recording, trigger: .manual) == nil)
            environment.summaries.startSummary(for: meeting, provider: .openAI, model: "synthetic", template: .general)
            #expect(environment.summaries.state(for: meeting.id).generation == nil)
            await renderer.release()
            let residual = try await erase.value
            #expect(residual == 0)
            #expect(erased)
            #expect(await renderer.cancelled)
            #expect(await renderer.installed)
            #expect(!environment.playbackEnhancement.isEnhancing(recording))
            #expect(!AudioFileStore.hasEnhancedAudio(fileName: name))
            #expect(try context.fetchCount(FetchDescriptor<Recording>()) == 0)
            #expect(!work.isErasing)
        }
    }
}
