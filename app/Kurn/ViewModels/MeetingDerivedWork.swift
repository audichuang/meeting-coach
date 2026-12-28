import Foundation
import Observation
import SwiftData

/// The same coordinators that the scene and background runner use. Single and
/// bulk deletes notify us only after the store commits. Erasing the library
/// instead drains writers before the file sweep.
@MainActor
@Observable
final class MeetingDerivedWork {
    private let summaries: SummaryViewModel
    private let transcription: TranscriptionCoordinator
    private let enhancement: PlaybackEnhancementViewModel
    private let chats: MeetingChatStore
    private let erase: (ModelContext) throws -> Int

    private(set) var isErasing = false {
        didSet {
            summaries.isErasingLibrary = isErasing
            transcription.isErasingLibrary = isErasing
            enhancement.isErasingLibrary = isErasing
            chats.isErasingLibrary = isErasing
        }
    }

    init(
        summaries: SummaryViewModel,
        transcription: TranscriptionCoordinator,
        enhancement: PlaybackEnhancementViewModel,
        chats: MeetingChatStore,
        erase: @escaping (ModelContext) throws -> Int
    ) {
        self.summaries = summaries
        self.transcription = transcription
        self.enhancement = enhancement
        self.chats = chats
        self.erase = erase
    }

    func meetingsDeleted(_ meetingIDs: Set<UUID>, recordings: Set<UUID>) {
        stopRecordingWork(recordings)
        summaries.cancelSummaries(for: meetingIDs)
        transcription.cancelWork(forDeletedMeetings: meetingIDs)
        chats.discard(meetingIDs: meetingIDs)
        for id in meetingIDs { ReadAloudController.shared.stop(owner: id) }
    }

    func recordingsDeleted(_ recordingIDs: Set<UUID>, in meetingIDs: Set<UUID>) {
        stopRecordingWork(recordingIDs)
        summaries.restartSummaries(afterRecordingDeletedIn: meetingIDs)
        if let index = transcription.semanticIndexCoordinator {
            Task { await index.backfill() }
        }
    }

    private func stopRecordingWork(_ ids: Set<UUID>) {
        transcription.cancelWork(forDeletedRecordings: ids)
        enhancement.cancel(recordingIDs: ids)
    }

    func eraseAll() async throws -> Int {
        let context = transcription.modelContext
        let reader = ReadAloudController.shared
        if let id = reader.item?.ownerID,
           try context.fetchCount(FetchDescriptor<Meeting>(predicate: #Predicate { $0.id == id })) > 0 {
            reader.stop(owner: id)
        }
        isErasing = true
        defer { isErasing = false }
        summaries.cancelAllSummaries()
        transcription.cancelAllWork()
        enhancement.cancelAll()
        chats.discardAll()
        await summaries.waitUntilIdle()
        await transcription.waitUntilIdle()
        await enhancement.waitUntilIdle()
        // Capture rows exist before the recording command router becomes active.
        let recordings = try context.fetch(FetchDescriptor<Recording>())
        try MeetingLibrary.requireNoCaptureInProgress(recordings.filter(\.isRecordedOnThisDevice))
        return try erase(context)
    }
}
