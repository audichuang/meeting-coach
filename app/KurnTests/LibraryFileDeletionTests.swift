import CloudKit
import Foundation
import KurnCore
import Testing
@testable import Kurn

extension RecordingsDirectorySuite.LibraryFileSyncTests {
    @Test func emptyStoreAfterSignOutAndBackInWhileClosedKeepsBothCopies() async throws {
        let name = "\(UUID().uuidString)_5.m4a"
        let url = try writeRecording(name, "old")
        defer { AudioFileStore.delete(fileName: name) }
        let remote = FakeLibraryFileRemote()
        let sync = makeSync(remote)
        finishImport(sync)
        await sync.reconcile([.init(kind: .recording, fileName: name, isReady: true)])

        let relaunched = makeSync(remote)
        finishImport(relaunched)
        await relaunched.reconcile([])

        #expect(remote.deleted.isEmpty)
        #expect(remote.stored[name] == Data("old".utf8))
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(LibraryFileSync.syncedFiles(in: defaults) == [name])
    }

    private func finishImport(_ sync: LibraryFileSync) {
        let status = LibrarySyncStatus(isEnabled: true, fileSync: sync)
        status.setAccountAvailable(true)
        status.record(id: UUID(), isImport: true, endedAt: Date(), succeeded: true)
    }

    enum FirstRowArrival: CaseIterable { case duringProbe, afterFailedProbe, afterRelaunch }

    @Test(arguments: FirstRowArrival.allCases)
    func firstNewRowAfterEmptyStoreDoesNotEraseOldAudio(_ arrival: FirstRowArrival) async throws {
        let container = TestModelContainer.make()
        let context = container.mainContext
        let name = "\(UUID()).m4a"
        let url = try writeRecording(name, "original")
        defer { AudioFileStore.delete(fileName: name) }
        let history = LibraryFileHistory(defaults: defaults)
        history.synced = [name]
        history.accounts = [name: "original"]
        let remote = FakeLibraryFileRemote()
        var sync = makeSync(remote)
        func addFirstRow() throws {
            let meeting = Meeting(title: "New")
            context.insert(meeting)
            context.insert(Recording(meeting: meeting, fileName: "\(UUID()).m4a", duration: 0, captureState: .recording))
            try context.save()
        }
        switch arrival {
        case .duringProbe:
            finishImport(sync)
            remote.beforeExists = { try addFirstRow() }
        case .afterFailedProbe:
            finishImport(sync)
            remote.beforeExists = { throw CKError(.networkUnavailable) }
            await sync.sync(context: context)
            #expect(history.synced == [name])
            remote.beforeExists = {}
            try addFirstRow()
        case .afterRelaunch:
            await sync.sync(context: context) // No account or completed import yet.
            #expect(history.synced == [name])
            sync = makeSync(remote)
            finishImport(sync)
            try addFirstRow()
        }
        await sync.sync(context: context)
        #expect(history.synced.isEmpty)
        #expect(FileManager.default.contents(atPath: url.path) == Data("original".utf8))
    }

    @Test func partialImportOnlyRestoresDeletionForReturningRows() async throws {
        let first = "\(UUID()).m4a", missing = "\(UUID()).m4a"
        let firstURL = try writeRecording(first, "compacted")
        let missingURL = try writeRecording(missing, "keep")
        defer {
            AudioFileStore.delete(fileName: first)
            AudioFileStore.delete(fileName: missing)
        }
        let history = LibraryFileHistory(defaults: defaults)
        history.synced = [first, missing]
        history.accounts = [first: "original", missing: "original"]
        let remote = FakeLibraryFileRemote()
        remote.seed(first, Data("original".utf8))
        let sync = makeSync(remote)
        await sync.reconcile([])
        #expect(history.synced == [first, missing])
        await sync.reconcile([.init(kind: .recording, fileName: first, isReady: true)])
        #expect(remote.stored[first] == Data("original".utf8))
        remote.removeElsewhere(first)
        finishImport(sync)
        await sync.reconcile(remainingRows)
        #expect(!FileManager.default.fileExists(atPath: firstURL.path))
        #expect(FileManager.default.contents(atPath: missingURL.path) == Data("keep".utf8))
        #expect(history.synced.isEmpty)
    }

    @Test func emptyStoreOnRecheckForgetsRemoteLossButKeepsAllLocalFiles() async throws {
        let container = TestModelContainer.make()
        let context = container.mainContext
        let meeting = Meeting(title: "Last row")
        let last = Recording(meeting: meeting, fileName: "\(UUID()).m4a", duration: 0, captureState: .recording)
        context.insert(meeting)
        context.insert(last)
        try context.save()
        let remote = FakeLibraryFileRemote()
        let sync = makeSync(remote)
        finishImport(sync)
        let audio = "\(UUID()).m4a", picture = "\(UUID()).jpg", document = "\(UUID()).pdf"
        let explicit = "\(UUID()).m4a"
        let names: Set = [audio, picture, document, explicit]
        let history = LibraryFileHistory(defaults: defaults)
        history.accounts = Dictionary(uniqueKeysWithValues: names.map { ($0, "original") })
        history.synced = names
        history.enqueue([explicit])
        remote.seed(explicit, Data([1]))
        let urls = [
            try writeRecording(audio, "audio"),
            try PhotoFileStore.ensurePhotosDirectory().appendingPathComponent(picture),
            try AttachmentFileStore.ensureAttachmentsDirectory().appendingPathComponent(document)
        ]
        defer {
            AudioFileStore.delete(fileName: audio)
            AudioFileStore.delete(fileName: explicit)
            PhotoFileStore.delete(fileName: picture)
            AttachmentFileStore.delete(fileName: document)
        }
        _ = try writeRecording(explicit, "deleted")
        for url in urls { try Data([7]).write(to: url) }
        remote.beforeExists = {
            remote.beforeExists = {}
            context.delete(last)
            try context.save()
        }
        await sync.sync(context: context)
        #expect(history.synced.isEmpty)
        #expect(names.isDisjoint(with: history.accounts.keys))
        #expect(history.pending.isEmpty)
        #expect(remote.deleted == [explicit])
        #expect(!FileManager.default.fileExists(atPath: AudioFileStore.resolveURL(fileName: explicit).path))
        for url in urls { #expect(FileManager.default.contents(atPath: url.path) == Data([7])) }
    }

    // A completely empty store is ambiguous even with confirmed remote absence.
    private var remainingRows: [LibraryFileSync.Item] {
        [.init(kind: .recording, fileName: "other.m4a", isReady: false)]
    }

    @Test func deletingBeforeTransferTurnRemovesRemoteAttachment() async throws {
        let container = TestModelContainer.make()
        let context = container.mainContext
        let meeting = Meeting(title: "Queued")
        let audio = "\(UUID()).m4a", document = "\(UUID()).pdf"
        let attachment = MeetingAttachment(meeting: meeting, fileName: document, displayName: "A", pageCount: 1)
        context.insert(meeting)
        context.insert(Recording(meeting: meeting, fileName: audio, duration: 1))
        context.insert(attachment)
        try context.save()
        let history = LibraryFileHistory(defaults: defaults)
        let remote = FakeLibraryFileRemote()
        remote.seed(document, Data([1]))
        let sync = makeSync(remote)
        finishImport(sync)
        remote.beforeDownload = {
            remote.beforeDownload = {}
            do {
                try MeetingLibrary(context: context, fileHistory: history).deleteAttachment(attachment)
            } catch { Issue.record(error) }
        }
        await sync.sync(context: context)
        #expect(history.pending == [document])
        await sync.sync(context: context)
        #expect(remote.deleted == [document])
        #expect(remote.stored[document] == nil)
    }

    @Test func prebindingRequiresStableRowsAndNeverReassignsExistingOwnersOrLegacyNames() async throws {
        let container = TestModelContainer.make()
        let context = container.mainContext
        let meeting = Meeting(title: "Pending")
        context.insert(meeting)
        let first = "\(UUID()).m4a", old = "\(UUID()).m4a", legacy = "\(UUID()).m4a"
        for name in [first, old, legacy] {
            context.insert(Recording(meeting: meeting, fileName: name, duration: 0, captureState: .recording))
        }
        try context.save()
        let history = LibraryFileHistory(defaults: defaults)
        history.accounts = [old: "different"]
        history.synced = [legacy]
        let remote = FakeLibraryFileRemote()
        let sync = makeSync(remote)
        sync.accountAvailable = true
        await sync.sync(context: context)
        #expect(history.accounts == [old: "different"])
        finishImport(sync)
        sync.accountAvailable = nil
        await sync.sync(context: context)
        #expect(history.accounts == [old: "different"])
        sync.accountAvailable = true
        let additional = "\(UUID()).m4a"
        remote.beforeAccountID = {
            remote.beforeAccountID = {}
            context.insert(Recording(meeting: meeting, fileName: additional, duration: 0, captureState: .recording))
            do { try context.save() } catch { Issue.record(error) }
        }
        await sync.sync(context: context)
        #expect(history.accounts == [old: "different"])
        await sync.sync(context: context)
        #expect(history.accounts == [first: "original", additional: "original", old: "different"])
    }

    @Test func onlySameAccountConfirmedRemoteAbsenceRemovesLocalCopy() async throws {
        let name = "\(UUID())_1.m4a"
        let url = try writeRecording(name, "keep")
        defer { AudioFileStore.delete(fileName: name) }
        let remote = FakeLibraryFileRemote()
        let item = LibraryFileSync.Item(kind: .recording, fileName: name, isReady: true)
        let original = makeSync(remote)
        finishImport(original)
        await original.reconcile([item])
        remote.removeElsewhere(name)

        let sync = makeSync(remote)
        sync.accountAvailable = true
        await sync.reconcile(remainingRows) // Initial import hasn't completed.
        #expect(FileManager.default.fileExists(atPath: url.path))
        finishImport(sync)
        for available in [false, nil, true] as [Bool?] {
            sync.accountAvailable = available
            remote.account = available == true ? "different" : "original"
            await sync.reconcile(remainingRows)
            #expect(FileManager.default.fileExists(atPath: url.path))
        }
        remote.account = nil
        await sync.reconcile(remainingRows)
        #expect(FileManager.default.fileExists(atPath: url.path))
        remote.account = "original"
        let offline = LibraryFileSync(remote: remote, defaults: defaults, path: {
            .init(isExpensive: false, isConstrained: false, isConnected: false)
        })
        finishImport(offline)
        await offline.reconcile(remainingRows)
        #expect(FileManager.default.fileExists(atPath: url.path))

        remote.beforeExists = { throw CKError(.networkUnavailable) }
        await sync.reconcile(remainingRows)
        #expect(FileManager.default.fileExists(atPath: url.path))
        remote.beforeExists = { remote.account = "different" }
        await sync.reconcile(remainingRows)
        #expect(FileManager.default.fileExists(atPath: url.path))

        remote.account = "original"
        remote.beforeExists = {}
        await sync.reconcile(remainingRows)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(LibraryFileSync.syncedFiles(in: defaults).isEmpty)
        #expect(remote.deleted.isEmpty)
    }

    @Test func lostUploadReplyAndMissingRowNeverAuthorizeDeletion() async throws {
        let name = "\(UUID()).m4a"
        let url = try writeRecording(name, "only copy")
        defer { AudioFileStore.delete(fileName: name) }
        let remote = FakeLibraryFileRemote()
        let sync = makeSync(remote)
        finishImport(sync)
        remote.uploadErrors = [CKError(.serverResponseLost)]
        await sync.reconcile([.init(kind: .recording, fileName: name, isReady: true)])
        #expect(sync.protectedUploads.contains(name))
        let next = makeSync(remote)
        finishImport(next)
        await next.reconcile([])
        #expect(remote.deleted.isEmpty)
        #expect(try Data(contentsOf: url) == Data("only copy".utf8))
    }

    @Test func outstandingAndFailedImportsDeferDeletionUntilSuccess() async throws {
        let name = "\(UUID()).m4a"
        let url = try writeRecording(name, "old")
        defer { AudioFileStore.delete(fileName: name) }
        let remote = FakeLibraryFileRemote()
        let sync = makeSync(remote)
        let status = LibrarySyncStatus(isEnabled: true, fileSync: sync)
        status.setAccountAvailable(true)
        await sync.reconcile([.init(kind: .recording, fileName: name, isReady: true)])
        remote.removeElsewhere(name)
        let first = UUID(), second = UUID()
        status.record(id: first, isImport: true, endedAt: nil, succeeded: false)
        status.record(id: second, isImport: true, endedAt: nil, succeeded: false)
        status.record(id: first, isImport: true, endedAt: Date(), succeeded: true)
        await sync.reconcile(remainingRows)
        #expect(FileManager.default.fileExists(atPath: url.path))
        status.record(id: second, isImport: true, endedAt: Date(), succeeded: false)
        await sync.reconcile(remainingRows)
        #expect(FileManager.default.fileExists(atPath: url.path))
        status.record(id: UUID(), isImport: true, endedAt: Date(), succeeded: true)
        await sync.reconcile(remainingRows)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func switchingDuringUploadCannotCreateEvidenceForTheOldAccount() async throws {
        let name = "\(UUID()).m4a"
        let url = try writeRecording(name, "keep")
        defer { AudioFileStore.delete(fileName: name) }
        let remote = FakeLibraryFileRemote()
        remote.beforeUpload = { remote.account = "different" }
        let sync = makeSync(remote)
        finishImport(sync)
        await sync.reconcile([.init(kind: .recording, fileName: name, isReady: true)])
        remote.account = "original"
        remote.removeElsewhere(name)
        await sync.reconcile([])
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(remote.deleted.isEmpty)
    }

    @Test func returningRowDuringRemoteProbePreventsLocalRemoval() async throws {
        let name = "\(UUID())_2.m4a"
        let url = try writeRecording(name, "original")
        defer { AudioFileStore.delete(fileName: name) }
        let remote = FakeLibraryFileRemote()
        let sync = makeSync(remote)
        finishImport(sync)
        let item = LibraryFileSync.Item(kind: .recording, fileName: name, isReady: true)
        await sync.reconcile([item])
        remote.removeElsewhere(name)
        remote.beforeExists = { await sync.reconcile([item]) }
        await sync.reconcile([])
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(remote.deleted.isEmpty)
    }

    @Test func failedLegacyDownloadCannotProveOwnershipOfARestoredFile() async throws {
        let name = "\(UUID()).m4a"
        defaults.set([name], forKey: "librarySync.syncedFiles")
        let remote = FakeLibraryFileRemote()
        let sync = makeSync(remote)
        finishImport(sync)
        await sync.reconcile([.init(kind: .recording, fileName: name, isReady: true)])
        let url = try writeRecording(name, "restored")
        defer { AudioFileStore.delete(fileName: name) }
        await sync.reconcile([])
        #expect(try Data(contentsOf: url) == Data("restored".utf8))
        #expect(remote.deleted.isEmpty)
    }

    @Test func oldSyncedNamesNeedPositiveEvidenceBeforeFollowingAnotherDevicesDelete() async throws {
        let name = "\(UUID())_3.m4a"
        let url = try writeRecording(name, "legacy")
        defer { AudioFileStore.delete(fileName: name) }
        defaults.set([name], forKey: LibraryFileSync.syncedFilesKey)
        let remote = FakeLibraryFileRemote()
        let sync = makeSync(remote)
        finishImport(sync)
        await sync.reconcile(remainingRows)
        await sync.reconcile(remainingRows)
        #expect(FileManager.default.fileExists(atPath: url.path))
        remote.seed(name, Data("legacy".utf8))
        await sync.reconcile([.init(kind: .recording, fileName: name, isReady: true)])
        await sync.reconcile(remainingRows)
        #expect(FileManager.default.fileExists(atPath: url.path))
        remote.removeElsewhere(name)
        await sync.reconcile(remainingRows)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(remote.deleted.isEmpty)
    }

    @Test func restoredRowCancelsOnlyItsOwnAccountsPendingDeleteAfterImport() async throws {
        let history = LibraryFileHistory(defaults: defaults)
        let name = "\(UUID()).m4a"
        history.accounts = [name: "original"]
        history.synced = [name]
        history.enqueue([name])
        let remote = FakeLibraryFileRemote()
        remote.seed(name, Data([1]))
        let sync = makeSync(remote)
        let item = LibraryFileSync.Item(kind: .recording, fileName: name, isReady: false)
        sync.accountAvailable = true
        await sync.reconcile([item])
        #expect(history.pending == [name])
        finishImport(sync)
        remote.account = "different"
        await sync.reconcile([item])
        #expect(history.pending == [name])
        remote.account = "original"
        await sync.reconcile([item])
        #expect(history.pending.isEmpty)
        #expect(history.accounts[name] == "original")
        #expect(history.synced == [name])
        let relaunched = makeSync(remote)
        finishImport(relaunched)
        await relaunched.reconcile([])
        #expect(remote.deleted.isEmpty)
        #expect(remote.stored[name] == Data([1]))
    }

    enum Deletion: CaseIterable {
        case meeting, selection, recording, photo, attachment, eraseAll
    }

    @Test(arguments: Deletion.allCases)
    func committedDeleteSurvivesOfflineRelaunchAndRetriesOnlyOnOriginalAccount(_ action: Deletion) async throws {
        let container = TestModelContainer.make()
        let context = container.mainContext
        let meeting = Meeting(title: "Files")
        let audio = "\(UUID()).m4a", picture = "\(UUID()).jpg", document = "\(UUID()).pdf"
        let recording = Recording(meeting: meeting, fileName: audio, duration: 1)
        let photo = MeetingPhoto(recording: recording, fileName: picture, capturedAt: 1)
        let attachment = MeetingAttachment(meeting: meeting, fileName: document, displayName: "A", pageCount: 1)
        context.insert(meeting)
        context.insert(recording)
        context.insert(photo)
        context.insert(attachment)
        try context.save()
        defer {
            AudioFileStore.delete(fileName: audio)
            PhotoFileStore.delete(fileName: picture)
            AttachmentFileStore.delete(fileName: document)
        }
        let remote = FakeLibraryFileRemote()
        let names: Set<String> = [audio, picture, document]
        for name in names { remote.seed(name, Data([1])) }
        let first = makeSync(remote)
        finishImport(first)
        await first.sync(context: context)
        let history = LibraryFileHistory(defaults: defaults)
        let library = MeetingLibrary(context: context, fileHistory: history)
        let expected: Set<String>
        switch action {
        case .meeting: try library.deleteMeeting(meeting); expected = names
        case .selection: try library.deleteMeetings([meeting]); expected = names
        case .recording: try library.deleteRecording(recording); expected = [audio, picture]
        case .photo: try library.deletePhoto(photo); expected = [picture]
        case .attachment: try library.deleteAttachment(attachment); expected = [document]
        case .eraseAll:
            try LibraryEraser.eraseAll(context: context, fileHistory: history, removeFiles: { 0 })
            expected = names
        }
        let offline = LibraryFileSync(remote: remote, defaults: defaults, path: {
            .init(isExpensive: false, isConstrained: false, isConnected: false)
        })
        finishImport(offline)
        await offline.sync(context: context)
        #expect(remote.deleted.isEmpty)

        let next = makeSync(remote)
        next.accountAvailable = true
        await next.sync(context: context)
        #expect(remote.deleted.isEmpty)
        remote.account = "different"
        finishImport(next)
        await next.sync(context: context)
        #expect(remote.deleted.isEmpty)
        remote.account = "original"
        next.accountAvailable = false
        await next.sync(context: context)
        next.accountAvailable = nil
        await next.sync(context: context)
        #expect(remote.deleted.isEmpty)
        finishImport(next)
        remote.deleteFails = true
        await next.sync(context: context)
        #expect(remote.deleted == expected.sorted())
        #expect(Set(remote.stored.keys) == names)
        remote.deleteFails = false
        let retry = makeSync(remote)
        finishImport(retry)
        await retry.sync(context: context)
        await retry.sync(context: context)
        #expect(remote.deleted == expected.sorted() + expected.sorted())
        #expect(Set(remote.stored.keys) == names.subtracting(expected))
    }

    @Test func failedModelCommitDoesNotQueueRemoteRemoval() async throws {
        let container = TestModelContainer.make()
        let context = container.mainContext
        let meeting = Meeting(title: "Keep")
        let name = "\(UUID()).m4a"
        context.insert(meeting)
        context.insert(Recording(meeting: meeting, fileName: name, duration: 1))
        try context.save()
        _ = try writeRecording(name, "keep")
        defer { AudioFileStore.delete(fileName: name) }
        let remote = FakeLibraryFileRemote()
        let sync = makeSync(remote)
        finishImport(sync)
        await sync.sync(context: context)
        let library = MeetingLibrary(context: context, fileHistory: LibraryFileHistory(defaults: defaults), persist: { _ in .persistenceFailed("test") })
        #expect(throws: AppError.self) { try library.deleteMeeting(meeting) }
        await sync.reconcile([])
        #expect(remote.deleted.isEmpty)
        #expect(remote.stored[name] != nil)
    }
}
