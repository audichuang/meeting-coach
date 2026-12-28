//
//  SemanticIndexCoordinatorTests.swift
//  KurnTests
//
//  `SemanticIndexCoordinator` over an in-memory store with a deterministic
//  embedder: a meeting's passages are replaced wholesale, an embedder failure
//  keeps what was there, and the backfill and rebuild runs pick exactly the
//  meetings whose index is missing or was built by another model.
//

import Foundation
import KurnCore
import SwiftData
import Testing
@testable import Kurn

@MainActor
struct SemanticIndexCoordinatorTests {

    private struct EmbedderDown: Error {}

    private final class ScriptedEmbedder: TextEmbedding, @unchecked Sendable {
        let modelIdentifier: String
        private let lock = NSLock()
        var onEmbed: (@MainActor @Sendable () throws -> Void)?
        private var _calls = 0
        private var _failure: Error?
        private var _emptyVectors = false

        init(modelIdentifier: String = "stub-v1") {
            self.modelIdentifier = modelIdentifier
        }

        var calls: Int { lock.withLock { _calls } }
        func fail(with error: Error?) { lock.withLock { _failure = error } }
        func returnEmptyVectors() { lock.withLock { _emptyVectors = true } }

        func embed(_ texts: [String]) async throws -> [[Float]] {
            let (failure, empty) = lock.withLock { () -> (Error?, Bool) in
                _calls += 1
                return (_failure, _emptyVectors)
            }
            try await onEmbed?()
            if let failure { throw failure }
            return texts.map { _ in empty ? [] : [1, 0, 0] }
        }
    }

    @MainActor
    private struct Harness {
        let context: ModelContext
        let embedder: ScriptedEmbedder
        let settings: AppSettings
        let coordinator: SemanticIndexCoordinator

        init(enabled: Bool = true, withSettings: Bool = true) {
            context = ModelContext(TestModelContainer.make())
            embedder = ScriptedEmbedder()
            settings = MeetingFixtures.isolatedSettings()
            settings.semanticSearchEnabled = enabled
            coordinator = SemanticIndexCoordinator(
                modelContext: context,
                appSettings: withSettings ? settings : nil,
                indexService: SemanticIndexService(embedder: embedder)
            )
        }

        func staleChunk(for meeting: Meeting, model: String = "stub-v0") {
            context.insert(SemanticChunk(
                meeting: meeting,
                recordingID: UUID(),
                text: "stale passage",
                startTime: 0,
                endTime: 1,
                speakerLabel: "Speaker 1",
                vector: [0, 1, 0],
                modelIdentifier: model
            ))
            try? context.save()
        }
    }

    @Test(arguments: [true, false])
    func queuedMeetingsDeletedBeforeTheirTurnAreNotEmbedded(rebuild: Bool) async throws {
        let harness = Harness()
        let context = harness.context
        let meetings = [MeetingFixtures.transcribed("One", in: context), MeetingFixtures.transcribed("Two", in: context)]
        harness.embedder.onEmbed = {
            for meeting in meetings where !harness.coordinator.indexingMeetingIDs.contains(meeting.id) {
                context.delete(meeting)
            }
            try context.save()
            harness.embedder.onEmbed = nil
        }
        if rebuild { await harness.coordinator.rebuild() } else { await harness.coordinator.backfill() }
        #expect(harness.embedder.calls == 1)
        #expect(harness.coordinator.indexedChunkCount() == 1)
    }

    @Test(arguments: [true, false])
    func transcriptChangeDuringBackfillDiscardsOldEmbeddings(cleared: Bool) async throws {
        let harness = Harness()
        let meeting = MeetingFixtures.transcribed("Test", in: harness.context)
        let transcript = try #require(meeting.recordings.first?.transcript)
        harness.staleChunk(for: meeting)
        harness.embedder.onEmbed = {
            harness.embedder.onEmbed = nil
            transcript.segments = cleared ? [] : [
                TranscriptSegment(speakerLabel: "A", startTime: 1, endTime: 2, text: "revised passage")
            ]
            try harness.context.save()
        }

        await harness.coordinator.backfill()

        #expect(harness.embedder.calls == (cleared ? 1 : 2))
        #expect(meeting.semanticChunks.map(\.text) == (cleared ? [] : ["revised passage"]))
        #expect(harness.coordinator.indexingMeetingIDs.isEmpty)
        #expect(!harness.coordinator.isBackfilling)
    }

    @Test func deletionDuringEmbeddingDoesNotRecreateChunks() async throws {
        let harness = Harness()
        let meeting = MeetingFixtures.transcribed("Test", in: harness.context)
        harness.embedder.onEmbed = {
            // A late index save would commit the pending deletion itself.
            harness.context.delete(meeting)
        }
        await harness.coordinator.index(meeting)
        harness.embedder.onEmbed = nil
        #expect(harness.embedder.calls == 1)
        #expect(harness.context.hasChanges)
        #expect(harness.coordinator.indexedChunkCount() == 0)
    }

    @Test(arguments: [false, true], [false, true])
    func deletingOneRecordingInvalidatesOnlyDerivedContent(rollback: Bool, withPhoto: Bool) throws {
        let harness = Harness()
        let context = harness.context
        let meeting = MeetingFixtures.transcribed("Test", in: context)
        let recording = try #require(meeting.recordings.first)
        harness.staleChunk(for: meeting)
        let wiki = WikiArticle(meeting: meeting, bodyMarkdown: "old", meetingTitleSnapshot: "Test",
                               meetingDate: Date(), sourceContentHash: "old", generatorModelIdentifier: "test")
        context.insert(wiki)
        if withPhoto {
            context.insert(MeetingPhoto(recording: recording, fileName: "\(UUID()).jpg", capturedAt: 0))
        }
        context.insert(Summary(meeting: meeting, templateName: "Test", provider: .openAI, model: "synthetic"))
        try context.save()
        var notified = false
        let library = MeetingLibrary(
            context: context, persist: { rollback ? .persistenceFailed("disk") : $0.saveOrError() },
            onRecordingsDeleted: { _, _ in notified = true }
        )
        if rollback {
            #expect(throws: AppError.self) { try library.deleteRecording(recording) }
        } else {
            try library.deleteRecording(recording)
        }
        #expect(notified == !rollback)
        #expect(context.hasChanges == false)
        #expect(try context.fetchCount(FetchDescriptor<Recording>()) == (rollback ? 1 : 0))
        #expect(try context.fetchCount(FetchDescriptor<Transcript>()) == (rollback ? 1 : 0))
        #expect(try context.fetchCount(FetchDescriptor<MeetingPhoto>()) == (rollback && withPhoto ? 1 : 0))
        #expect(try context.fetchCount(FetchDescriptor<WikiArticle>()) == (rollback ? 1 : 0))
        #expect(harness.coordinator.indexedChunkCount() == (rollback ? 1 : 0))
        #expect((meeting.wikiArticle != nil) == rollback)
        if rollback {
            #expect(meeting.recordings.first?.transcript?.segments.first?.text == "we ship on monday")
            #expect(meeting.semanticChunks.first?.text == "stale passage")
        }
        #expect(try context.fetchCount(FetchDescriptor<Summary>()) == 1)
    }

    @Test func deletingOneRecordingReindexesRemainingTranscript() async throws {
        let harness = Harness()
        let context = harness.context
        let meeting = MeetingFixtures.transcribed("Test", in: context)
        let kept = try #require(meeting.recordings.first)
        let removed = Recording(meeting: meeting, fileName: "\(UUID()).m4a", duration: 60, transcriptionStatus: .done)
        context.insert(removed)
        let transcript = Transcript(
            recording: removed,
            segments: [TranscriptSegment(speakerLabel: "A", startTime: 0, endTime: 1, text: "removed content")],
            language: "en"
        )
        context.insert(transcript)
        removed.transcript = transcript
        try context.save()
        await harness.coordinator.index(meeting)
        #expect(meeting.semanticChunks.contains { $0.recordingID == removed.id })
        let work = MeetingDerivedWork(
            summaries: SummaryViewModel(modelContext: context),
            transcription: TranscriptionCoordinator(modelContext: context, semanticIndexCoordinator: harness.coordinator),
            enhancement: PlaybackEnhancementViewModel(modelContext: context),
            chats: MeetingChatStore(modelContext: context), erase: { _ in 0 }
        )
        let library = MeetingLibrary(context: context, onRecordingsDeleted: work.recordingsDeleted)
        try library.deleteRecording(removed)
        for _ in 0..<100 where harness.embedder.calls < 2 || harness.coordinator.isBackfilling {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(harness.embedder.calls == 2)
        #expect(meeting.semanticChunks.map(\.recordingID) == [kept.id])
    }

    @Test func discardingACaptureKeepsTheExistingIndex() throws {
        let harness = Harness()
        let meeting = MeetingFixtures.transcribed("Test", in: harness.context)
        harness.staleChunk(for: meeting)
        let capture = Recording(meeting: meeting, fileName: "capture.m4a", duration: 0)
        harness.context.insert(capture)
        MeetingLibrary.deleteRecordingRows(capture, in: harness.context)
        try harness.context.save()
        #expect(harness.coordinator.indexedChunkCount() == 1)
    }

    // MARK: - Single meeting

    @Test func indexingStoresThePassagesWithTheEmbeddersModel() async {
        let harness = Harness()
        let meeting = MeetingFixtures.transcribed("Planning", in: harness.context)

        await harness.coordinator.index(meeting)

        #expect(meeting.semanticChunks.count == 1)
        #expect(meeting.semanticChunks.first?.modelIdentifier == "stub-v1")
        #expect(meeting.semanticChunks.first?.text.contains("we ship on monday") == true)
        #expect(harness.coordinator.indexedChunkCount() == 1)
        #expect(harness.coordinator.indexingMeetingIDs.isEmpty)
    }

    @Test func reindexingReplacesRatherThanAppends() async {
        let harness = Harness()
        let meeting = MeetingFixtures.transcribed("Planning", in: harness.context)
        harness.staleChunk(for: meeting)

        await harness.coordinator.index(meeting)

        #expect(meeting.semanticChunks.count == 1)
        #expect(meeting.semanticChunks.allSatisfy { $0.modelIdentifier == "stub-v1" })
    }

    @Test func aMeetingWithoutTranscriptLosesItsStaleChunks() async {
        let harness = Harness()
        let meeting = Meeting(title: "Empty")
        harness.context.insert(meeting)
        harness.staleChunk(for: meeting)

        await harness.coordinator.index(meeting)

        #expect(meeting.semanticChunks.isEmpty)
        #expect(harness.embedder.calls == 0)
    }

    @Test func anEmbedderFailureKeepsTheExistingIndex() async {
        let harness = Harness()
        let meeting = MeetingFixtures.transcribed("Planning", in: harness.context)
        harness.staleChunk(for: meeting)
        harness.embedder.fail(with: EmbedderDown())

        await harness.coordinator.index(meeting)

        #expect(meeting.semanticChunks.map(\.text) == ["stale passage"])
    }

    @Test func cancellationKeepsTheExistingIndex() async {
        let harness = Harness()
        let meeting = MeetingFixtures.transcribed("Planning", in: harness.context)
        harness.staleChunk(for: meeting)
        harness.embedder.fail(with: CancellationError())

        await harness.coordinator.index(meeting)

        #expect(meeting.semanticChunks.map(\.text) == ["stale passage"])
    }

    @Test func emptyVectorsLeaveTheIndexUntouched() async {
        let harness = Harness()
        let meeting = MeetingFixtures.transcribed("Planning", in: harness.context)
        harness.staleChunk(for: meeting)
        harness.embedder.returnEmptyVectors()

        await harness.coordinator.index(meeting)

        #expect(meeting.semanticChunks.map(\.text) == ["stale passage"])
    }

    // MARK: - Backfill / maintenance

    @Test func backfillIndexesMissingAndOutdatedMeetingsOnly() async {
        let harness = Harness()
        MeetingFixtures.transcribed("Missing", in: harness.context)
        let outdated = MeetingFixtures.transcribed("Outdated", in: harness.context)
        harness.staleChunk(for: outdated)
        let current = MeetingFixtures.transcribed("Current", in: harness.context)
        harness.staleChunk(for: current, model: "stub-v1")
        harness.context.insert(Meeting(title: "No transcript"))

        await harness.coordinator.backfill()

        #expect(harness.embedder.calls == 2)
        #expect(outdated.semanticChunks.allSatisfy { $0.modelIdentifier == "stub-v1" })
        #expect(current.semanticChunks.map(\.text) == ["stale passage"])
        #expect(!harness.coordinator.isBackfilling)
    }

    @Test func backfillDoesNothingWhenOffOrWithoutSettings() async {
        let disabled = Harness(enabled: false)
        MeetingFixtures.transcribed("Planning", in: disabled.context)
        await disabled.coordinator.backfill()

        let unset = Harness(withSettings: false)
        MeetingFixtures.transcribed("Planning", in: unset.context)
        await unset.coordinator.backfill()

        #expect(disabled.embedder.calls == 0)
        #expect(unset.embedder.calls == 0)
    }

    @Test func backfillWithNothingStaleEmbedsNothing() async {
        let harness = Harness()
        let meeting = MeetingFixtures.transcribed("Planning", in: harness.context)
        await harness.coordinator.index(meeting)

        await harness.coordinator.backfill()

        #expect(harness.embedder.calls == 1)
    }

    @Test func clearIndexDeletesEveryPassage() async {
        let harness = Harness()
        let meeting = MeetingFixtures.transcribed("Planning", in: harness.context)
        await harness.coordinator.index(meeting)

        harness.coordinator.clearIndex()

        #expect(harness.coordinator.indexedChunkCount() == 0)
    }

    @Test func rebuildReindexesEveryTranscribedMeetingEvenWhenDisabled() async {
        let harness = Harness(enabled: false)
        let first = MeetingFixtures.transcribed("First", in: harness.context)
        let second = MeetingFixtures.transcribed("Second", in: harness.context)
        harness.staleChunk(for: first, model: "stub-v1")
        harness.context.insert(Meeting(title: "No transcript"))

        await harness.coordinator.rebuild()

        #expect(harness.embedder.calls == 2)
        #expect(first.semanticChunks.count == 1)
        #expect(first.semanticChunks.first?.text != "stale passage")
        #expect(second.semanticChunks.count == 1)
    }
}
