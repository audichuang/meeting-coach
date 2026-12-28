//
//  RecordingOperationJournalTests.swift
//  KurnTests
//
//  Crash-point coverage for the durable operation journal: each test writes
//  the exact on-disk state a process death leaves behind at one boundary —
//  a journal record in a given state plus files in trash or not — and
//  asserts `replay(context:)` converges it. Replaying twice must be safe.
//

import Foundation
import KurnCore
import SwiftData
import Testing
@testable import Kurn

// Nested so `RecordingsDirectorySuite`'s `.serialized` covers it.
extension RecordingsDirectorySuite {
@MainActor
struct RecordingOperationJournalTests {

    private func makeContext() -> ModelContext {
        ModelContext(TestModelContainer.make())
    }

    private func makeAudioFile() throws -> (name: String, url: URL) {
        let directory = AudioFileStore.recordingsDirectoryURL
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let name = "kurn-journal-test-\(UUID().uuidString).m4a"
        let url = directory.appendingPathComponent(name)
        try Data([0x00, 0x01, 0x02, 0x03]).write(to: url)
        return (name, url)
    }

    /// Simulate a death at a given boundary by writing the journal record
    /// directly, exactly as `performDelete` would have left it.
    private func writeRecord(
        id: UUID,
        kind: RecordingOperationJournal.Kind,
        fileNames: [String],
        state: RecordingOperationJournal.State
    ) throws {
        let parent = try AudioFileStore.ensureRecordingsDirectory()
        let directory = try RecordingProtection.ensureProtectedDirectory(
            named: RecordingProtection.journalDirectoryName,
            in: parent
        )
        let record = RecordingOperationJournal.Record(
            id: id, kind: kind, fileNames: fileNames, startedAt: Date(), state: state
        )
        try JSONEncoder().encode(record)
            .write(to: directory.appendingPathComponent("\(id.uuidString).json"), options: .atomic)
    }

    private func hasRecord(_ id: UUID) -> Bool {
        RecordingOperationJournal.pendingRecords().contains { $0.id == id }
    }

    // MARK: - performDelete

    @Test func localOnlyDeletesAndCommittedReplayQueuePreviouslyBoundNames() throws {
        let container = TestModelContainer.make()
        let context = container.mainContext
        let history = LibraryFileHistory(defaults: .standard)
        let direct = "\(UUID()).m4a", single = "\(UUID()).m4a", erased = "\(UUID()).m4a"
        let committed = "\(UUID()).m4a", unknown = "\(UUID()).m4a", trashed = "\(UUID()).m4a"
        let expected: Set = [direct, single, erased, committed]
        let bound = expected.union([trashed])
        for name in bound { history.accounts[name] = "previous" }
        defer { history.forget(bound.union([unknown])) }
        let meeting = Meeting(title: "Local")
        let recording = Recording(meeting: meeting, fileName: single, duration: 1)
        context.insert(meeting)
        context.insert(recording)
        context.insert(Recording(meeting: meeting, fileName: erased, duration: 1))
        try context.save()
        try MeetingLibrary(context: context).deleteRecording(recording)
        try LibraryEraser.eraseAll(context: context, removeFiles: { 0 })
        let failure = RecordingOperationJournal.performDelete(fileNames: [direct, unknown]) { nil }
        #expect(failure == nil)
        try writeRecord(id: UUID(), kind: .delete, fileNames: [committed], state: .committed)
        try writeRecord(id: UUID(), kind: .delete, fileNames: [trashed], state: .trashed)
        RecordingOperationJournal.replay(context: context, syncEnabled: false)
        #expect(history.pending.intersection(bound.union([unknown])) == expected)
    }

    @Test func performDeleteTrashesCommitsAndPurges() throws {
        let context = makeContext()
        let meeting = Meeting(title: "Standup", language: .english)
        context.insert(meeting)
        let file = try makeAudioFile()
        let recording = Recording(meeting: meeting, fileName: file.name, duration: 10)
        context.insert(recording)
        try context.save()

        let failure = RecordingOperationJournal.performDelete(fileNames: [file.name]) {
            context.delete(recording)
            return context.saveOrError()
        }

        #expect(failure == nil)
        #expect(!FileManager.default.fileExists(atPath: file.url.path))
        #expect(RecordingOperationJournal.pendingRecords().isEmpty)
    }

    @Test func performDeleteRestoresFilesWhenCommitFails() throws {
        let file = try makeAudioFile()
        defer { AudioFileStore.delete(fileName: file.name) }

        let failure = RecordingOperationJournal.performDelete(fileNames: [file.name]) {
            .persistenceFailed("injected")
        }

        #expect(failure != nil)
        #expect(FileManager.default.fileExists(atPath: file.url.path))
        #expect(RecordingOperationJournal.pendingRecords().isEmpty)
    }

    // MARK: - replay: delete crash points

    @Test func replayRollsBackIntentStateOperation() throws {
        // Death between the intent write and the model commit: the commit
        // provably never ran, so the files must come back.
        let context = makeContext()
        let file = try makeAudioFile()
        defer { AudioFileStore.delete(fileName: file.name) }
        let operationID = UUID()
        RecordingTrash.trash(fileNames: [file.name], operationID: operationID)
        try writeRecord(id: operationID, kind: .delete, fileNames: [file.name], state: .intent)

        RecordingOperationJournal.replay(context: context, syncEnabled: false)

        #expect(FileManager.default.fileExists(atPath: file.url.path))
        #expect(!hasRecord(operationID))
    }

    @Test func replayRestoresInDoubtOperationWhoseRowSurvived() throws {
        // Death in the in-doubt window (after the trash move, state advanced
        // to .trashed, but the save never committed): the surviving row is
        // the authority, so the files must come back.
        let context = makeContext()
        let meeting = Meeting(title: "Standup", language: .english)
        context.insert(meeting)
        let file = try makeAudioFile()
        defer { AudioFileStore.delete(fileName: file.name) }
        let recording = Recording(meeting: meeting, fileName: file.name, duration: 10)
        context.insert(recording)
        try context.save()

        let operationID = UUID()
        RecordingTrash.trash(fileNames: [file.name], operationID: operationID)
        try writeRecord(id: operationID, kind: .delete, fileNames: [file.name], state: .trashed)

        RecordingOperationJournal.replay(context: context, syncEnabled: false)

        #expect(FileManager.default.fileExists(atPath: file.url.path))
        #expect(!hasRecord(operationID))
    }

    @Test func replayRestoresAnInDoubtAttachmentDeleteWhoseRowSurvived() throws {
        // A lone attachment delete owns no recording's file name; its own
        // surviving row must still bring the file back.
        let context = makeContext()
        let meeting = Meeting(title: "Standup", language: .english)
        context.insert(meeting)
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).pdf")
        try Data([0x25, 0x50]).write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        let fileName = try AttachmentFileStore.importCopy(of: source, meetingID: meeting.id)
        defer { AttachmentFileStore.delete(fileName: fileName) }
        context.insert(MeetingAttachment(meeting: meeting, fileName: fileName, displayName: "Agenda.pdf"))
        try context.save()

        let operationID = UUID()
        RecordingTrash.trash(fileNames: [fileName], operationID: operationID)
        try writeRecord(id: operationID, kind: .delete, fileNames: [fileName], state: .trashed)

        RecordingOperationJournal.replay(context: context, syncEnabled: false)

        #expect(FileManager.default.fileExists(atPath: AttachmentFileStore.resolveURL(fileName: fileName).path))
        #expect(!hasRecord(operationID))
    }

    @Test func replayPurgesInDoubtOperationWhoseRowIsGone() throws {
        // Same in-doubt window, but the save did commit before the death:
        // no row references the file, so the trashed copy is discarded.
        let context = makeContext()
        let file = try makeAudioFile()
        let operationID = UUID()
        RecordingTrash.trash(fileNames: [file.name], operationID: operationID)
        try writeRecord(id: operationID, kind: .delete, fileNames: [file.name], state: .trashed)

        RecordingOperationJournal.replay(context: context, syncEnabled: false)

        RecordingTrash.restore(operationID: operationID)
        #expect(!FileManager.default.fileExists(atPath: file.url.path))
        #expect(!hasRecord(operationID))
    }

    @Test func mirroredStoreOnlyReplaysCommittedDeletes() throws {
        let defaults = try #require(UserDefaults(suiteName: "Journal-\(UUID())"))
        let history = LibraryFileHistory(defaults: defaults)
        let context = makeContext()
        let committed = try makeAudioFile()
        let interrupted = try makeAudioFile()
        defer {
            AudioFileStore.delete(fileName: committed.name)
            AudioFileStore.delete(fileName: interrupted.name)
        }
        history.accounts = [committed.name: "original", interrupted.name: "original"]
        for (file, state) in [(committed, RecordingOperationJournal.State.committed), (interrupted, .trashed)] {
            let id = UUID()
            RecordingTrash.trash(fileNames: [file.name], operationID: id)
            try writeRecord(id: id, kind: .delete, fileNames: [file.name], state: state)
        }
        RecordingOperationJournal.replay(context: context, fileHistory: history, syncEnabled: true)
        #expect(history.pending == [committed.name])
        #expect(!FileManager.default.fileExists(atPath: committed.url.path))
        #expect(FileManager.default.fileExists(atPath: interrupted.url.path))
    }

    @Test func mirroredTrashWithoutCommitEvidenceSurvivesARestoreCollision() throws {
        let context = makeContext()
        let file = try makeAudioFile()
        let id = UUID()
        defer {
            RecordingTrash.purge(operationID: id)
            AudioFileStore.delete(fileName: file.name)
        }
        let original = try Data(contentsOf: file.url)
        RecordingTrash.trash(fileNames: [file.name], operationID: id)
        try Data([7]).write(to: file.url)
        RecordingTrash.sweep(context: context, syncEnabled: true)
        #expect(try Data(contentsOf: file.url) == Data([7]))
        try FileManager.default.removeItem(at: file.url)
        RecordingTrash.sweep(context: context, syncEnabled: true)
        #expect(try Data(contentsOf: file.url) == original)
    }

    @Test func replayPurgesCommittedOperation() throws {
        // Death between the .committed marker and the purge: only the purge
        // remains, replayed forward without consulting the store.
        let context = makeContext()
        let file = try makeAudioFile()
        let operationID = UUID()
        RecordingTrash.trash(fileNames: [file.name], operationID: operationID)
        try writeRecord(id: operationID, kind: .delete, fileNames: [file.name], state: .committed)

        RecordingOperationJournal.replay(context: context, syncEnabled: false)

        RecordingTrash.restore(operationID: operationID)
        #expect(!FileManager.default.fileExists(atPath: file.url.path))
        #expect(!hasRecord(operationID))
    }

    @Test func replayingTwiceIsSafe() throws {
        let context = makeContext()
        let file = try makeAudioFile()
        defer { AudioFileStore.delete(fileName: file.name) }
        let operationID = UUID()
        RecordingTrash.trash(fileNames: [file.name], operationID: operationID)
        try writeRecord(id: operationID, kind: .delete, fileNames: [file.name], state: .intent)

        RecordingOperationJournal.replay(context: context, syncEnabled: false)
        RecordingOperationJournal.replay(context: context, syncEnabled: false)

        #expect(FileManager.default.fileExists(atPath: file.url.path))
        #expect(RecordingOperationJournal.pendingRecords().isEmpty)
    }

    // MARK: - replay: replace crash point

    @Test func replayClearsUnfinishedReplaceAndKeepsTheFile() throws {
        // Death after `replaceItemAt` but before the record was removed: the
        // swap itself is atomic, so the file must be untouched and readable.
        let context = makeContext()
        let file = try makeAudioFile()
        defer { AudioFileStore.delete(fileName: file.name) }
        let operationID = UUID()
        try writeRecord(id: operationID, kind: .replace, fileNames: [file.name], state: .intent)

        RecordingOperationJournal.replay(context: context, syncEnabled: false)

        #expect(FileManager.default.fileExists(atPath: file.url.path))
        #expect(!hasRecord(operationID))
    }

    // MARK: - begin/finish replace

    @Test func beginAndFinishReplaceLeaveNoRecordBehind() throws {
        let operationID = RecordingOperationJournal.beginReplace(fileName: "any.m4a")
        let id = try #require(operationID)
        #expect(hasRecord(id))

        RecordingOperationJournal.finishReplace(operationID)
        #expect(!hasRecord(id))
    }

    // MARK: - unjournaled fallback

    @Test func performDeleteStillWorksWhenJournalCannotBeWritten() throws {
        // With the journal directory replaced by a plain file, the intent
        // write fails; the delete must degrade to journal-less
        // trash-then-purge instead of blocking the user action.
        let fm = FileManager.default
        let journalURL = RecordingOperationJournal.journalDirectoryURL
        try? fm.removeItem(at: journalURL)
        try Data([0x01]).write(to: journalURL)
        defer { try? fm.removeItem(at: journalURL) }

        let file = try makeAudioFile()

        let failure = RecordingOperationJournal.performDelete(fileNames: [file.name]) { nil }

        #expect(failure == nil)
        #expect(!FileManager.default.fileExists(atPath: file.url.path))
    }

    @Test func performDeleteWithdrawsTheRecordWhenAStateMarkerCannotBeWritten() throws {
        // The intent write succeeds, then the `.trashed` marker fails. A record
        // frozen at `.intent` would make a later replay roll back a commit that
        // did happen, so the journal must withdraw it, report the failure, and
        // let the delete finish unjournaled.
        let capture = ReliabilityEventCapture()
        capture.install()
        defer { capture.uninstall() }
        let file = try makeAudioFile()
        _ = try RecordingProtection.ensureProtectedDirectory(
            named: RecordingProtection.journalDirectoryName, in: AudioFileStore.ensureRecordingsDirectory()
        )
        let fm = FailAfterFirstProtectionStampFileManager(watchedSuffix: RecordingProtection.journalDirectoryName)

        let failure = RecordingOperationJournal.performDelete(fileNames: [file.name], fileManager: fm) { nil }

        #expect(failure == nil)
        #expect(!FileManager.default.fileExists(atPath: file.url.path))
        #expect(RecordingOperationJournal.pendingRecords().isEmpty)
        let advanceFailures = capture.recorded.filter { $0.code == "journal_advance_failed" }
        #expect(advanceFailures.count == 1)
        #expect(advanceFailures.first?.operation == RecordingOperationJournal.reliabilityOperation)
        #expect(advanceFailures.first?.stage == "trashed")
    }

    // MARK: - unreadable records

    @Test func pendingRecordsSetsAsideAnUnreadableRecordInsteadOfDroppingIt() throws {
        let capture = ReliabilityEventCapture()
        capture.install()
        defer { capture.uninstall() }
        let parent = try AudioFileStore.ensureRecordingsDirectory()
        let directory = try RecordingProtection.ensureProtectedDirectory(
            named: RecordingProtection.journalDirectoryName, in: parent
        )
        let corruptID = UUID()
        let corruptURL = directory.appendingPathComponent("\(corruptID.uuidString).json")
        try Data("{not json".utf8).write(to: corruptURL, options: .atomic)
        let readableID = UUID()
        try writeRecord(id: readableID, kind: .replace, fileNames: ["x.m4a"], state: .intent)
        defer {
            RecordingOperationJournal.removeRecord(readableID)
            try? FileManager.default.removeItem(at: RecordingOperationJournal.unreadableDirectoryURL)
        }

        let records = RecordingOperationJournal.pendingRecords()

        #expect(records.contains { $0.id == readableID })
        #expect(!FileManager.default.fileExists(atPath: corruptURL.path))
        let setAside = RecordingOperationJournal.unreadableDirectoryURL
            .appendingPathComponent("\(corruptID.uuidString).json")
        #expect(FileManager.default.fileExists(atPath: setAside.path))
        let unreadableEvents = capture.recorded.filter { $0.code == "journal_record_unreadable" }
        #expect(unreadableEvents.count == 1)
        #expect(unreadableEvents.first?.operationID.value == String(corruptID.uuidString.prefix(8)))
        #expect(unreadableEvents.first?.outcome == .failed)

        // Idempotent: the set-aside record is not rediscovered or re-reported.
        #expect(RecordingOperationJournal.pendingRecords().contains { $0.id == readableID })
        #expect(capture.recorded.filter { $0.code == "journal_record_unreadable" }.count == 1)
    }

    // MARK: - delete-all residual reporting

    @Test func deleteAllAudioReportsFilesItCouldNotRemove() throws {
        let file = try makeAudioFile()
        defer { AudioFileStore.delete(fileName: file.name) }

        let residual = AudioFileStore.deleteAllAudio(fileManager: RemoveRefusingFileManager())

        #expect(residual >= 1)
        #expect(FileManager.default.fileExists(atPath: file.url.path))
    }

    @Test func deleteAllAudioReportsZeroResidualsOnACleanWipe() throws {
        _ = try makeAudioFile()

        let residual = AudioFileStore.deleteAllAudio()

        #expect(residual == 0)
    }
}
}

/// Deterministic fault injection: refuses every `removeItem`, simulating a
/// file the filesystem will not let go of during "Delete All Data".
private final class RemoveRefusingFileManager: FileManager, @unchecked Sendable {
    override func removeItem(at URL: URL) throws {
        throw CocoaError(.fileWriteNoPermission)
    }
}

/// Deterministic fault injection: the journal directory's protection
/// re-stamp (part of every record write) succeeds once, then fails — so the
/// intent record lands and the first state-marker rewrite does not.
private final class FailAfterFirstProtectionStampFileManager: FileManager, @unchecked Sendable {
    private let watchedSuffix: String
    private let lock = NSLock()
    private var stamps = 0

    init(watchedSuffix: String) {
        self.watchedSuffix = watchedSuffix
        super.init()
    }

    override func setAttributes(_ attributes: [FileAttributeKey: Any], ofItemAtPath path: String) throws {
        guard (path as NSString).lastPathComponent == watchedSuffix else {
            return try super.setAttributes(attributes, ofItemAtPath: path)
        }
        lock.lock()
        stamps += 1
        let shouldFail = stamps > 1
        lock.unlock()
        if shouldFail { throw CocoaError(.fileWriteNoPermission) }
        try super.setAttributes(attributes, ofItemAtPath: path)
    }
}
