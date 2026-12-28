import CloudKit
import Foundation
import KurnCore
import SwiftData
import Testing
@testable import Kurn

extension RecordingsDirectorySuite {
@MainActor
struct LibraryTransferRecoveryTests {
    let defaults = UserDefaults(suiteName: "Recovery-\(UUID())")!
    let remote = FakeLibraryFileRemote()
    let item = LibraryFileSync.Item(kind: .recording, fileName: "\(UUID()).m4a", isReady: true)
    var local: URL { item.kind.localURL(fileName: item.fileName) }
    func makeSync(check: @escaping (Int64) throws -> Void = { _ in }) -> LibraryFileSync {
        LibraryFileSync(remote: remote, defaults: defaults, path: { .init(isExpensive: false, isConstrained: false) },
                        checkSpace: check)
    }

    @Test func lostUploadReplyAlwaysProbesBeforeResending() async throws {
        _ = try item.kind.ensureDirectory()
        try Data([1]).write(to: local)
        defer { try? FileManager.default.removeItem(at: local) }
        for code in [CKError.Code.serverResponseLost, .operationCancelled] {
            let sync = makeSync()
            LibraryFileSync.forgetSyncedFiles(in: defaults)
            remote.calls = []
            remote.uploadErrors = [CKError(code)]
            remote.commitBeforeError = true
            await sync.reconcile([item])
            await makeSync().reconcile([item])
            #expect(remote.calls == ["upload", "exists"])
        }
    }

    @Test func offlineAndMissingAccountWaitThenResume() async {
        for code in [CKError.Code.networkUnavailable, .networkFailure, .accountTemporarilyUnavailable, .notAuthenticated] {
            let account = code == .notAuthenticated || code == .accountTemporarilyUnavailable
            var connected = true
            let sync = LibraryFileSync(remote: remote, defaults: defaults, path: {
                .init(isExpensive: false, isConstrained: false, isConnected: connected)
            })
            remote.beforeDownload = { connected = account }
            remote.calls = []
            remote.downloadErrors = Array(repeating: CKError(code), count: 3)
            await sync.reconcile([item])
            #expect(remote.calls == ["download"])
            #expect(sync.states[item.fileName] == (account ? .waitingForAccount : .waitingForNetwork))
            remote.downloadErrors = []
            remote.beforeDownload = {}
            await sync.reconcile([item]) // Unrelated metadata import.
            #expect(remote.calls == ["download"])
            if account {
                let status = LibrarySyncStatus(isEnabled: true, fileSync: sync)
                status.accountChanged()
            } else {
                connected = true
                sync.networkChanged()
            }
            await sync.reconcile([item])
            #expect(remote.calls == ["download", "download"])
        }
    }

    @Test func backoffSkipsOnlyDeferredFileAndPlaybackBypassesDeadline() async throws {
        let other = LibraryFileSync.Item(kind: .recording, fileName: "\(UUID()).m4a", isReady: true)
        let sync = makeSync()
        remote.downloadErrors = [CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 600])]
        await sync.reconcile([item, other])
        #expect(remote.calls == ["download", "download"])
        await sync.reconcile([item, other])
        #expect(remote.calls.count == 2)
        remote.observe = { #expect($0.userInitiated) }
        #expect(try await !sync.fetchNow(item))
        #expect(remote.calls.count == 3)
    }

    @Test func missingSourceIsPolledOnlyWhenDue() async {
        let sync = makeSync()
        await sync.reconcile([item])
        await sync.reconcile([item])
        #expect(remote.calls == ["download"])
    }

    @Test func lateSourceKeepsPollingAtThirtyMinutesPastEightAttempts() async throws {
        var instant = Date()
        let sync = LibraryFileSync(remote: remote, defaults: defaults, path: { .init(isExpensive: false, isConstrained: false) },
                                   now: { instant })
        defer { try? FileManager.default.removeItem(at: local) }
        for (index, delay) in [30, 120, 300, 900, 1800, 1800, 1800, 1800, 1800].enumerated() {
            await sync.reconcile([item])
            #expect(sync.states[item.fileName] == .notOnThisDevice)
            #expect(remote.calls.count == index + 1)
            instant.addTimeInterval(Double(delay - 1))
            await sync.reconcile([item])
            #expect(remote.calls.count == index + 1)
            instant.addTimeInterval(1)
        }
        // Polling for a source that hasn't uploaded yet doesn't consume the error retry budget.
        remote.downloadErrors = [CKError(.serviceUnavailable)]
        await sync.reconcile([item])
        #expect(sync.states[item.fileName] == .waitingToRetry)
        instant.addTimeInterval(1800)
        remote.seed(item.fileName, Data([42]))
        await sync.reconcile([item])
        #expect(sync.states[item.fileName] == .backedUp)
        #expect(try Data(contentsOf: local) == Data([42]))
    }

    @Test func eighthDuePassStopsUntilManualRetryAndLogsPublicErrorCode() async {
        var instant = Date()
        var codes: [String] = []
        let failure = CKError(.serviceUnavailable)
        remote.downloadErrors = Array(repeating: failure, count: 8)
        let sync = LibraryFileSync(remote: remote, defaults: defaults, path: { .init(isExpensive: false, isConstrained: false) },
                                   now: { instant }, logFailure: { name, code in
            #expect(name == item.fileName)
            codes.append(code)
        })
        for attempt in 1...8 {
            await sync.reconcile([item])
            #expect(remote.calls.count == attempt)
            instant.addTimeInterval(1801)
        }
        guard case .failed = sync.states[item.fileName] else { Issue.record("Expected exhausted retry budget"); return }
        await sync.reconcile([item])
        #expect(remote.calls.count == 8)
        #expect(codes == Array(repeating: failure.publicLogCode, count: 8))
        await sync.retry(item)
        #expect(remote.calls.count == 9)
        #expect(sync.states[item.fileName] == .notOnThisDevice)
    }

    @Test(arguments: [nil, .networkUnavailable, .networkFailure] as [CKError.Code?])
    func activeWakeRecoversOnConnectedPathWithoutExternalEvent(_ code: CKError.Code?) async throws {
        if let code { remote.downloadErrors = [CKError(code)] }
        let start = Date()
        var instant = start
        let (alarms, scheduled) = AsyncStream<Date>.makeStream()
        let (ticks, clock) = AsyncStream<Void>.makeStream()
        let (downloads, arrived) = AsyncStream<Void>.makeStream()
        let sync = LibraryFileSync(remote: remote, defaults: defaults, path: { .init(isExpensive: false, isConstrained: false) },
                                   now: { instant }, sleepUntil: { date in
            scheduled.yield(date)
            for await _ in ticks { break }
        })
        defer { sync.setActive(false); try? FileManager.default.removeItem(at: local) }
        sync.setActive(true)
        await sync.reconcile([item])
        #expect(sync.states[item.fileName] == (code == nil ? .notOnThisDevice : .waitingToRetry))
        _ = try #require(sync.nextWakeDate)
        var alarmsIterator = alarms.makeAsyncIterator()
        #expect(await alarmsIterator.next() == start.addingTimeInterval(30))
        remote.seed(item.fileName, Data([1]))
        remote.observe = { _ in arrived.finish() }
        instant.addTimeInterval(30)
        clock.yield(())
        for await _ in downloads {}
        #expect(try await sync.fetchNow(item))
        #expect(remote.calls == ["download", "download"])
        #expect(sync.states[item.fileName] == .backedUp)
    }

    @Test func policyChangeCancelsSentUploadAndRechecksRemote() async throws {
        _ = try item.kind.ensureDirectory()
        try Data([1]).write(to: local)
        defer { try? FileManager.default.removeItem(at: local) }
        var allowsCellular = true
        let sync = LibraryFileSync(remote: remote, defaults: defaults, policy: {
            .init(allowsExpensiveAccess: allowsCellular, allowsConstrainedAccess: false)
        }, path: { .init(isExpensive: true, isConstrained: false) })
        let (started, entered) = AsyncStream<Void>.makeStream()
        let (release, resume) = AsyncStream<Void>.makeStream()
        var cancelled = false
        remote.beforeUpload = {
            entered.finish()
            for await _ in release {}
            cancelled = Task.isCancelled
        }
        remote.commitBeforeError = true
        remote.uploadErrors = [CKError(.operationCancelled)]
        let pass = Task { await sync.reconcile([item]) }
        for await _ in started {}
        allowsCellular = false
        sync.networkChanged()
        resume.finish()
        await pass.value
        #expect(cancelled)
        #expect(sync.states[item.fileName] == .waitingForWiFi)
        allowsCellular = true
        sync.networkChanged()
        await sync.reconcile([item])
        #expect(remote.calls == ["upload", "exists"])
    }

    @Test func retryRechecksWhetherRowStillExists() async {
        let sync = makeSync()
        remote.downloadErrors = [CKError(.assetFileNotFound)]
        await sync.reconcile([item])
        await sync.reconcile([])
        await sync.retry(item)
        #expect(remote.calls == ["download"])
    }

    @Test func deletingDuringManualRetryDrainsUploadBeforeRemoteDelete() async throws {
        let container = TestModelContainer.make()
        let context = container.mainContext
        let meeting = Meeting(title: "Sample")
        let recording = Recording(meeting: meeting, fileName: item.fileName, duration: 1)
        context.insert(meeting)
        context.insert(recording)
        try context.save()
        _ = try item.kind.ensureDirectory()
        try Data([1]).write(to: local)
        defer { try? FileManager.default.removeItem(at: local) }
        let sync = makeSync()
        let status = LibrarySyncStatus(isEnabled: true, fileSync: sync)
        status.setAccountAvailable(true)
        status.record(id: UUID(), isImport: true, endedAt: Date(), succeeded: true)
        remote.uploadErrors = [CKError(.quotaExceeded)]
        await sync.sync(context: context)
        #expect(sync.protectedUploads.isEmpty)
        let (started, entered) = AsyncStream<Void>.makeStream()
        let (release, resume) = AsyncStream<Void>.makeStream()
        remote.beforeUpload = {
            entered.finish()
            for await _ in release {}
        }
        let retry = Task { await sync.retry(item, context: context) }
        for await _ in started {}
        #expect(!sync.beginCompaction(item.fileName))
        try MeetingLibrary(context: context, fileHistory: LibraryFileHistory(defaults: defaults)).deleteRecording(recording)
        await sync.sync(context: context)
        #expect(remote.deleted.isEmpty)
        resume.finish()
        await retry.value
        #expect(remote.deleted == [item.fileName])
        #expect(remote.stored.isEmpty)
        #expect(sync.states[item.fileName] == nil)
        #expect(!FileManager.default.fileExists(atPath: local.path))
    }

    @Test func compactionReservationDefersCloudReadUntilSwapEnds() async throws {
        _ = try item.kind.ensureDirectory()
        try Data([1]).write(to: local)
        defer { try? FileManager.default.removeItem(at: local) }
        let sync = makeSync()
        #expect(sync.beginCompaction(item.fileName))
        await sync.reconcile([item])
        #expect(remote.calls.isEmpty)
        let (uploads, seen) = AsyncStream<Void>.makeStream()
        remote.observe = { _ in seen.finish() }
        sync.endCompaction(item.fileName)
        for await _ in uploads {}
        #expect(remote.calls == ["upload"])
    }

    @Test func removesAbandonedPartialBeforeCheckingSpace() async throws {
        _ = try item.kind.ensureDirectory()
        let partial = local.appendingPathExtension("download")
        try Data([1]).write(to: partial)
        defer { try? FileManager.default.removeItem(at: partial) }
        await makeSync(check: { _ in #expect(!FileManager.default.fileExists(atPath: partial.path)) }).reconcile([item])
    }

    @Test func checksFetchedAssetSizeBeforePublishingCopy() async {
        let bytes = Data(repeating: 1, count: 1024)
        remote.seed(item.fileName, bytes)
        defer { try? FileManager.default.removeItem(at: local) }
        var checks: [Int64] = []
        let sync = makeSync(check: { required in
            checks.append(required)
            if checks.count == 2 { throw CocoaError(.fileWriteOutOfSpace) }
        })
        await sync.reconcile([item])
        #expect(checks.count == 2)
        #expect(checks.last == RecordingStorageMonitor.safetyReserveBytes + Int64(bytes.count))
        #expect(!FileManager.default.fileExists(atPath: local.path))
    }
}
}
