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

        @Test(arguments: [RecordingCaptureState.preparing, .recording, .finalizing])
        func eraseRechecksStoredCaptureAfterWaiting(state: RecordingCaptureState) async throws {
            let container = TestModelContainer.make()
            let context = container.mainContext
            let renderer = DelayedRenderer()
            let meeting = MeetingFixtures.transcribed("Existing", in: context)
            let recording = try #require(meeting.recordings.first)
            let name = recording.fileName
            defer { AudioFileStore.delete(fileName: name) }
            var erased = false
            let environment = AppComposition.makeEnvironment(
                container: container, settings: MeetingFixtures.isolatedSettings(),
                enhancementRenderer: renderer, eraseLibrary: { _ in erased = true; return 0 }
            )
            environment.playbackEnhancement.ensureEnhancedAudio(for: recording)
            await renderer.waitForStart()
            let erase = Task { try await environment.derivedWork.eraseAll() }
            while !environment.derivedWork.isErasing { await Task.yield() }
            let capture = Recording(meeting: meeting, fileName: "active.m4a", duration: 0, captureState: state)
            context.insert(capture)
            try context.save()
            await renderer.release()
            await #expect(throws: AppError.self) { try await erase.value }
            #expect(!erased)
            #expect(!environment.derivedWork.isErasing)
            #expect(try context.fetchCount(FetchDescriptor<Recording>()) == 2)
        }

        @Test func eraseStopsReadingADocumentWithoutAMeeting() async throws {
            let container = TestModelContainer.make()
            let settings = MeetingFixtures.isolatedSettings()
            let reader = ReadAloudController.shared
            let document = GeneratedDocument(
                title: "Plan", bodyMarkdown: "Test document", userPrompt: "Plan",
                sourceKind: .transcripts, sourceNames: [], sourceMeetingIDs: [], generatorModelIdentifier: "test"
            )
            container.mainContext.insert(document)
            try container.mainContext.save()
            let environment = AppComposition.makeEnvironment(
                container: container, settings: settings,
                eraseLibrary: { context in
                    #expect(!reader.isActive)
                    return try LibraryEraser.eraseAll(context: context, removeFiles: { 0 })
                }
            )
            defer { reader.stop() }
            reader.start(.document(document), settings: settings)
            try #require(reader.item?.ownerID == document.id)

            _ = try await environment.derivedWork.eraseAll()
            #expect(reader.item == nil)
        }

        @Test(arguments: [RecordingCaptureState.preparing, .recording, .finalizing])
        func eraseIgnoresCaptureOnAnotherDevice(state: RecordingCaptureState) async throws {
            let container = TestModelContainer.make()
            let context = container.mainContext
            let meeting = Meeting(title: "Remote")
            let capture = Recording(meeting: meeting, fileName: "\(UUID()).m4a", duration: 0, captureState: state)
            capture.originDeviceID = UUID().uuidString
            context.insert(meeting)
            context.insert(capture)
            try context.save()
            let environment = AppComposition.makeEnvironment(
                container: container, settings: MeetingFixtures.isolatedSettings(),
                eraseLibrary: { try LibraryEraser.eraseAll(context: $0, removeFiles: { 0 }) }
            )
            #expect(throws: AppError.self) { try environment.meetingLibrary.deleteRecording(capture) }
            _ = try await environment.derivedWork.eraseAll()
            #expect(try context.fetchCount(FetchDescriptor<Recording>()) == 0)
        }

        @Test(.timeLimit(.minutes(1)))
        func eraseCancelsButDoesNotWaitForUninterruptibleEnrichment() async throws {
            let container = TestModelContainer.make()
            var erased = false
            let environment = AppComposition.makeEnvironment(
                container: container, settings: MeetingFixtures.isolatedSettings(),
                eraseLibrary: { _ in erased = true; return 0 }
            )
            // Waiting on an unstructured system download ignores the caller's cancellation.
            let download = Task {
                do { try await Task.sleep(for: .seconds(30)) } catch { }
            }
            let task = Task { await download.value }
            environment.transcription.postTranscriptionTasks[UUID()] = task
            let erase = Task { try await environment.derivedWork.eraseAll() }
            for _ in 0..<100 where !erased { try await Task.sleep(for: .milliseconds(5)) }
            #expect(erased)
            #expect(task.isCancelled)
            download.cancel()
            await task.value
            _ = try await erase.value
        }

        @Test(.timeLimit(.minutes(1)))
        func eraseDrainsTranscriptionAndCorrectionAndDiscardsChat() async throws {
            let container = TestModelContainer.make()
            let context = container.mainContext
            let meeting = MeetingFixtures.transcribed("Synthetic", in: context)
            let corrected = try #require(meeting.recordings.first)
            let fileName = "\(UUID()).wav"
            let source = try AudioFixtures.wav(segments: [(220, 3.0)])
            let file = try AudioFileStore.ensureRecordingsDirectory().appendingPathComponent(fileName)
            try FileManager.default.moveItem(at: source, to: file)
            defer { AudioFileStore.delete(fileName: fileName) }
            let recording = Recording(meeting: meeting, fileName: fileName, duration: 3)
            context.insert(recording)
            try context.save()
            let engines = FakeEngines(regions: [SpeechRegion(start: 0.2, end: 1.2), SpeechRegion(start: 1.8, end: 2.8)])
            engines.transcriber.holdAfterFirstChunk()
            let coordinator = TranscriptionCoordinator(
                modelContext: context, transcriptionService: TranscriptionService(engines: engines.catalog),
                configuration: {
                    var config = PipelineConfiguration()
                    config.preprocessing = .none
                    config.diarization = .heuristic
                    config.transcription = .whisperAPI
                    config.cloudTranscriptionConsented = true
                    config.correction = .llm
                    config.correctionConsented = true
                    return config
                }
            )
            let chats = MeetingChatStore(modelContext: context) { _ in
                MeetingChatService(resolveProvider: { _, _ in GatedSummaryLLM() })
            }
            let chat = chats.viewModel(for: meeting)
            let work = MeetingDerivedWork(
                summaries: SummaryViewModel(modelContext: context), transcription: coordinator,
                enhancement: PlaybackEnhancementViewModel(modelContext: context), chats: chats,
                erase: { context in
                    #expect(!coordinator.isTranscribing(recording))
                    #expect(!coordinator.isRetryingCorrection(corrected))
                    #expect(!chat.isResponding)
                    #expect(chats.viewModel(for: meeting) !== chat)
                    return try LibraryEraser.eraseAll(context: context, removeFiles: { 0 })
                }
            )
            let task = try #require(coordinator.startTranscription(recording, trigger: .manual))
            for _ in 0..<2_000 where recording.transcriptionCheckpointData == nil {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(recording.transcriptionCheckpointData != nil)
            coordinator.retryCorrection(corrected)
            let correction = try #require(coordinator.correctionTasks[corrected.id])
            chat.send(question: "Why?", transcriptText: "Test", candidates: [], provider: .openAI, model: "synthetic")
            #expect(chat.isResponding)
            _ = try await work.eraseAll()
            #expect(task.isCancelled)
            #expect(correction.isCancelled)
            #expect(try context.fetchCount(FetchDescriptor<Transcript>()) == 0)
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
            let settings = MeetingFixtures.isolatedSettings()
            #expect(!environment.recordingSession.begin(meeting: meeting))
            let launcher = RecordingLauncher.shared
            launcher.configure(library: environment.meetingLibrary, settings: settings)
            #expect(!launcher.requestAutoStart())
            _ = launcher.consumePendingAutoStart()
            #expect(throws: AppError.self) { try environment.meetingLibrary.createMeeting(title: "During erase") }
            let importer = MeetingAudioImporter(
                library: environment.meetingLibrary, language: .english, coachUserName: nil,
                transcode: { _, _ in
                    Issue.record("Transcoded audio during erase")
                    throw CancellationError()
                }
            )
            let source = FileManager.default.temporaryDirectory.appendingPathComponent("blocked.wav")
            await #expect(throws: AppError.self) { _ = try await importer.importAudio(from: source) }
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
