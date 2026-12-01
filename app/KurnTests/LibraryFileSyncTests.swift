//
//  LibraryFileSyncTests.swift
//  KurnTests
//
//  The reconciliation behind iCloud file sync, against an in-memory remote.
//

import CloudKit
import Foundation
import KurnCore
import Testing
@testable import Kurn

@MainActor
final class FakeLibraryFileRemote: LibraryFileRemote {
    private(set) var stored: [String: Data] = [:]
    private(set) var deleted: [String] = []

    func seed(_ fileName: String, _ data: Data) { stored[fileName] = data }

    var downloadErrors: [Error] = []
    var uploadErrors: [Error] = []
    var commitBeforeError = false
    var calls: [String] = []
    var beforeUpload: () async -> Void = {}
    var beforeDownload: () async -> Void = {}
    var observe: (LibraryTransferOptions) -> Void = { _ in }

    func exists(fileName: String, options: LibraryTransferOptions) async throws -> Bool {
        calls.append("exists")
        return stored[fileName] != nil
    }

    func upload(fileName: String, from url: URL, options: LibraryTransferOptions) async throws {
        calls.append("upload")
        await beforeUpload()
        observe(options)
        if !uploadErrors.isEmpty {
            if commitBeforeError { stored[fileName] = try Data(contentsOf: url) }
            throw uploadErrors.removeFirst()
        }
        stored[fileName] = try Data(contentsOf: url)
    }

    func download(fileName: String, options: LibraryTransferOptions) async throws -> URL? {
        calls.append("download")
        await beforeDownload()
        observe(options)
        if !downloadErrors.isEmpty { throw downloadErrors.removeFirst() }
        guard let data = stored[fileName] else { return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try data.write(to: url)
        return url
    }

    func delete(fileNames: [String]) async -> Set<String> {
        deleted += fileNames
        for name in fileNames { stored[name] = nil }
        return Set(fileNames)
    }
}

// Nested so `RecordingsDirectorySuite`'s `.serialized` covers it: it writes
// into the real recordings directory.
extension RecordingsDirectorySuite {
@MainActor
struct LibraryFileSyncTests {
    private let defaults = UserDefaults(suiteName: "LibraryFileSyncTests-\(UUID().uuidString)")!

    private func makeSync(
        _ remote: FakeLibraryFileRemote,
        checkSpace: @escaping (Int64) throws -> Void = { _ in },
        now: @escaping () -> Date = Date.init
    ) -> LibraryFileSync {
        LibraryFileSync(remote: remote, defaults: defaults, path: { .init(isExpensive: false, isConstrained: false) },
                        checkSpace: checkSpace, now: now)
    }

    private func writeRecording(_ fileName: String, _ bytes: String) throws -> URL {
        let url = try AudioFileStore.ensureRecordingsDirectory().appendingPathComponent(fileName)
        try Data(bytes.utf8).write(to: url)
        return url
    }

    @Test func uploadsFinishedFilesButNotACaptureStillWriting() async throws {
        let done = "\(UUID().uuidString)_1.m4a"
        let live = "\(UUID().uuidString)_2.m4a"
        _ = try writeRecording(done, "done")
        _ = try writeRecording(live, "live")
        defer { AudioFileStore.delete(fileName: done); AudioFileStore.delete(fileName: live) }
        let remote = FakeLibraryFileRemote()
        let sync = makeSync(remote)

        await sync.reconcile([
            .init(kind: .recording, fileName: done, isReady: true),
            .init(kind: .recording, fileName: live, isReady: false)
        ])

        #expect(remote.stored.keys.sorted() == [done])
        #expect(LibraryFileSync.syncedFiles(in: defaults) == [done])
    }

    @Test func downloadsAFileThisDeviceIsMissing() async throws {
        let name = "\(UUID().uuidString)_3.m4a"
        defer { AudioFileStore.delete(fileName: name) }
        let remote = FakeLibraryFileRemote()
        remote.seed(name, Data("from the iPhone".utf8))
        let sync = makeSync(remote)

        await sync.reconcile([.init(kind: .recording, fileName: name, isReady: true)])

        let local = AudioFileStore.resolveURL(fileName: name)
        #expect(try String(contentsOf: local, encoding: .utf8) == "from the iPhone")
        #expect(LibraryFileSync.syncedFiles(in: defaults) == [name])
    }

    @Test func fetchNowDownloadsOneFileWholeAndMarksItSynced() async throws {
        let name = "\(UUID().uuidString)_8.m4a"
        defer { AudioFileStore.delete(fileName: name) }
        let remote = FakeLibraryFileRemote()
        remote.seed(name, Data("needed now".utf8))
        let sync = makeSync(remote)

        #expect(try await sync.fetchNow(.init(kind: .recording, fileName: name, isReady: true)))

        let local = AudioFileStore.resolveURL(fileName: name)
        #expect(try String(contentsOf: local, encoding: .utf8) == "needed now")
        #expect(!FileManager.default.fileExists(atPath: local.appendingPathExtension("download").path))
        #expect(sync.states[name] == .backedUp)
        #expect(LibraryFileSync.syncedFiles(in: defaults) == [name])
        // Already here: no second transfer.
        #expect(try await sync.fetchNow(.init(kind: .recording, fileName: name, isReady: true)))
    }

    @Test func fetchNowSaysWhenNoDeviceHasUploadedIt() async throws {
        let sync = makeSync(FakeLibraryFileRemote())
        #expect(try await !sync.fetchNow(.init(kind: .recording, fileName: "\(UUID().uuidString)_9.m4a", isReady: true)))
    }

    @Test func waitsForAFileNoDeviceHasUploadedYet() async throws {
        let name = "\(UUID().uuidString)_4.m4a"
        let sync = makeSync(FakeLibraryFileRemote())

        await sync.reconcile([.init(kind: .recording, fileName: name, isReady: true)])

        #expect(sync.states[name] == .notOnThisDevice)
        #expect(!FileManager.default.fileExists(atPath: AudioFileStore.resolveURL(fileName: name).path))
        #expect(LibraryFileSync.syncedFiles(in: defaults).isEmpty)
    }

    @Test func ambiguousUploadChecksBeforeResending() async throws {
        for committed in [true, false] {
            let name = UUID().uuidString + ".m4a"
            _ = try writeRecording(name, "audio")
            defer { AudioFileStore.delete(fileName: name) }
            let remote = FakeLibraryFileRemote()
            remote.uploadErrors = [URLError(.timedOut)]
            remote.commitBeforeError = committed
            var instant = Date()
            let sync = makeSync(remote, now: { instant })
            remote.observe = { options in
                #expect(!options.userInitiated)
                #expect(sync.states[name] == .uploading(nil))
                options.progress(0.4)
                #expect(sync.states[name] == .uploading(0.4))
            }
            await sync.reconcile([.init(kind: .recording, fileName: name, isReady: true)])
            #expect(remote.calls == ["upload"])
            instant.addTimeInterval(30)
            await sync.reconcile([.init(kind: .recording, fileName: name, isReady: true)])
            #expect(remote.calls == (committed ? ["upload", "exists"] : ["upload", "exists", "upload"]))
            #expect(sync.states[name] == .backedUp)
        }
    }

    @Test func boundedPassPreservesUnknownOutcomeAcrossRelaunch() async throws {
        let name = UUID().uuidString + ".m4a"
        _ = try writeRecording(name, "audio")
        defer { AudioFileStore.delete(fileName: name) }
        let remote = FakeLibraryFileRemote()
        remote.uploadErrors = Array(repeating: CKError(.networkFailure), count: 3)
        let sync = makeSync(remote)
        let item = LibraryFileSync.Item(kind: .recording, fileName: name, isReady: true)
        await sync.reconcile([item])
        #expect(sync.states[name] == .waitingForNetwork)
        #expect(remote.calls == ["upload"])
        remote.seed(name, Data("saved".utf8))
        await makeSync(remote).reconcile([item])
        #expect(remote.calls.last == "exists")
        #expect(LibraryFileSync.syncedFiles(in: defaults) == [name])
    }

    @Test func quotaFailureStaysUntilManualRetryAndDoesNotResyncCompaction() async throws {
        let name = UUID().uuidString + ".m4a"
        let url = try writeRecording(name, "before")
        defer { AudioFileStore.delete(fileName: name) }
        let remote = FakeLibraryFileRemote()
        remote.uploadErrors = [CKError(.quotaExceeded)]
        let sync = makeSync(remote)
        let item = LibraryFileSync.Item(kind: .recording, fileName: name, isReady: true)
        await sync.reconcile([item])
        let message = AppError.resourceUnavailable(NSLocalizedString("sync.file.quota", comment: "")).localizedDescription
        #expect(sync.states[name] == .failed(reason: message, retryable: false))
        await sync.reconcile([item])
        #expect(remote.calls == ["upload"])
        await sync.retry(item)
        try Data("after".utf8).write(to: url)
        await sync.reconcile([item])
        #expect(remote.calls == ["upload", "upload"])
        #expect(remote.stored[name] == Data("before".utf8))
    }

    @Test func blockedDownloadResumesWithLivePolicyAndReportsProgress() async throws {
        let name = UUID().uuidString + ".m4a"
        defer { AudioFileStore.delete(fileName: name) }
        let remote = FakeLibraryFileRemote()
        remote.seed(name, Data("audio".utf8))
        var allow = false
        let sync = LibraryFileSync(remote: remote, defaults: defaults, policy: {
            .init(allowsExpensiveAccess: allow, allowsConstrainedAccess: false)
        }, path: { .init(isExpensive: true, isConstrained: false) })
        let item = LibraryFileSync.Item(kind: .recording, fileName: name, isReady: true)
        await sync.reconcile([item])
        #expect(sync.states[name] == .waitingForWiFi)
        #expect(remote.calls.isEmpty)
        allow = true
        remote.observe = { options in
            #expect(options.allowsCellular && options.userInitiated)
            #expect(sync.states[name] == .downloading(nil))
            options.progress(0.7)
            #expect(sync.states[name] == .downloading(0.7))
        }
        #expect(try await sync.fetchNow(item))
        #expect(sync.states[name] == .backedUp)
    }

    @Test func playbackJoinsBackgroundDownload() async throws {
        let name = UUID().uuidString + ".m4a"
        defer { AudioFileStore.delete(fileName: name) }
        let remote = FakeLibraryFileRemote()
        remote.seed(name, Data("audio".utf8))
        let sync = makeSync(remote)
        let item = LibraryFileSync.Item(kind: .recording, fileName: name, isReady: true)
        let (started, entered) = AsyncStream<Void>.makeStream()
        let (release, resume) = AsyncStream<Void>.makeStream()
        remote.beforeDownload = {
            entered.finish()
            for await _ in release {}
        }
        let background = Task { await sync.reconcile([item]) }
        for await _ in started {}
        // Only release the remote after this main-actor caller suspends on the shared transfer.
        Task { @MainActor in resume.finish() }
        #expect(try await sync.fetchNow(item))
        await background.value
        #expect(remote.calls == ["download"])
    }

    @Test func showsQueuedFilesBeforeFirstUploadFinishes() async throws {
        let first = UUID().uuidString + ".m4a"
        let next = UUID().uuidString + ".m4a"
        _ = try writeRecording(first, "one")
        _ = try writeRecording(next, "two")
        defer { AudioFileStore.delete(fileName: first); AudioFileStore.delete(fileName: next) }
        let remote = FakeLibraryFileRemote()
        let sync = makeSync(remote)
        var firstProgress: LibraryTransferOptions?
        remote.observe = { options in
            if firstProgress == nil {
                #expect(sync.states[next] == .waitingToUpload)
                firstProgress = options
            }
        }
        await sync.reconcile([first, next].map { .init(kind: .recording, fileName: $0, isReady: true) })
        firstProgress?.progress(0.8)
        #expect(sync.states[first] == .backedUp)
        #expect(sync.states[next] == .backedUp)
    }

    @Test func shortOnSpaceFailsBeforeFetchingBytes() async {
        let name = UUID().uuidString + ".m4a"
        let remote = FakeLibraryFileRemote()
        let sync = makeSync(remote, checkSpace: { required in
            #expect(required == RecordingStorageMonitor.safetyReserveBytes)
            throw AppError.resourceUnavailable("Space")
        })
        await sync.reconcile([.init(kind: .recording, fileName: name, isReady: true)])
        #expect(sync.states[name] == .failed(reason: AppError.resourceUnavailable("Space").localizedDescription, retryable: true))
        #expect(remote.calls.isEmpty)
    }

    @Test func deletesASyncedFileWhoseRowIsGone() async throws {
        let name = "\(UUID().uuidString)_5.m4a"
        let url = try writeRecording(name, "old")
        defer { AudioFileStore.delete(fileName: name) }
        let remote = FakeLibraryFileRemote()
        let sync = makeSync(remote)
        await sync.reconcile([.init(kind: .recording, fileName: name, isReady: true)])

        await sync.reconcile([])

        #expect(remote.deleted == [name])
        #expect(remote.stored.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(LibraryFileSync.syncedFiles(in: defaults).isEmpty)
    }

    @Test func forgettingSyncedFilesKeepsEverything() async throws {
        let name = "\(UUID().uuidString)_6.m4a"
        let url = try writeRecording(name, "keep")
        defer { AudioFileStore.delete(fileName: name) }
        let remote = FakeLibraryFileRemote()
        let sync = makeSync(remote)
        await sync.reconcile([.init(kind: .recording, fileName: name, isReady: true)])

        LibraryFileSync.forgetSyncedFiles(in: defaults)
        await sync.reconcile([])

        #expect(remote.deleted.isEmpty)
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    @Test func aPassReadsTheStore() async throws {
        let container = TestModelContainer.make()
        let context = container.mainContext
        let meeting = Meeting(title: "Store")
        context.insert(meeting)
        let name = "\(UUID().uuidString)_7.m4a"
        _ = try writeRecording(name, "stored")
        defer { AudioFileStore.delete(fileName: name) }
        context.insert(Recording(meeting: meeting, fileName: name, duration: 1))
        try context.save()
        let remote = FakeLibraryFileRemote()

        await makeSync(remote).sync(context: context)

        #expect(remote.stored.keys.sorted() == [name])
    }

    @Test func listsTheFilesBehindEveryRow() throws {
        let container = TestModelContainer.make()
        let context = container.mainContext
        let meeting = Meeting(title: "Files")
        context.insert(meeting)
        let recording = Recording(meeting: meeting, fileName: "r.m4a", duration: 1, captureState: .recording)
        context.insert(recording)
        context.insert(MeetingPhoto(recording: recording, fileName: "p.jpg", capturedAt: 1))
        context.insert(MeetingAttachment(meeting: meeting, fileName: "a.pdf", displayName: "A", pageCount: 1))
        try context.save()

        let items = try LibraryFileSync.items(in: context)

        #expect(items.count == 3)
        #expect(items.contains(.init(kind: .recording, fileName: "r.m4a", isReady: false)))
        #expect(items.contains(.init(kind: .photo, fileName: "p.jpg", isReady: true)))
        #expect(items.contains(.init(kind: .attachment, fileName: "a.pdf", isReady: true)))
    }
}
}
