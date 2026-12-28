//
//  LibraryFileSync.swift
//  Kurn
//
//  Moves the files behind synced rows — recordings, photos, attachments —
//  between devices when `LibrarySync` is on. SwiftData mirrors only the
//  store, so a recording made on the iPhone would otherwise reach the iPad as
//  a row with no audio. Each file is one remote record keyed by its file name
//  (`CloudKitLibraryFileRemote`); the files never go into the store, which
//  would hold a second copy of every recording on each device.
//
//  Row absence may be temporary. Only committed local deletions authorize
//  remote writes. To follow another device's deletion we also require a
//  previously confirmed copy in this account and a fresh negative lookup.
//

import Foundation
import KurnCore
import Observation
import SwiftData

/// The remote half, injected so the reconciliation is testable without iCloud.
protocol LibraryFileRemote: Sendable {
    func accountID() async -> String?
    func upload(fileName: String, from url: URL, options: LibraryTransferOptions) async throws
    func exists(fileName: String, options: LibraryTransferOptions) async throws -> Bool
    /// A local copy of the remote file, or nil when no device has uploaded it yet.
    func download(fileName: String, options: LibraryTransferOptions) async throws -> URL?
    /// Returns the names that are no longer on the remote (deleted now or already gone).
    func delete(fileNames: [String], canDeleteBatch: @MainActor @Sendable () async -> Bool) async -> Set<String>
}

@MainActor
@Observable
final class LibraryFileSync {
    enum Kind: CaseIterable, Sendable {
        case recording, photo, attachment

        func localURL(fileName: String) -> URL {
            switch self {
            case .recording: AudioFileStore.resolveURL(fileName: fileName)
            case .photo: PhotoFileStore.resolveURL(fileName: fileName)
            case .attachment: AttachmentFileStore.resolveURL(fileName: fileName)
            }
        }

        func ensureDirectory() throws -> URL {
            switch self {
            case .recording: try AudioFileStore.ensureRecordingsDirectory()
            case .photo: try PhotoFileStore.ensurePhotosDirectory()
            case .attachment: try AttachmentFileStore.ensureAttachmentsDirectory()
            }
        }
    }

    struct Item: Equatable, Sendable {
        let kind: Kind
        let fileName: String
        /// False while a capture is still writing the file: never upload half a recording.
        let isReady: Bool
        func exists(in context: ModelContext) throws -> Bool {
            let name = fileName
            switch kind {
            case .recording: return try context.fetchCount(FetchDescriptor<Recording>(predicate: #Predicate { $0.fileName == name })) > 0
            case .photo: return try context.fetchCount(FetchDescriptor<MeetingPhoto>(predicate: #Predicate { $0.fileName == name })) > 0
            case .attachment: return try context.fetchCount(FetchDescriptor<MeetingAttachment>(predicate: #Predicate { $0.fileName == name })) > 0
            }
        }
    }

    nonisolated static let syncedFilesKey = LibraryFileHistory.syncedFilesKey
    private(set) var states: [String: LibraryFileState] = [:]
    @ObservationIgnored private var transfers: [String: Task<Bool, Error>] = [:]
    @ObservationIgnored private var progressTokens: [String: UUID] = [:]
    @ObservationIgnored private let remote: any LibraryFileRemote
    @ObservationIgnored private let history: LibraryFileHistory
    @ObservationIgnored private let policy: () -> LargeTransferPolicy
    @ObservationIgnored private let path: () -> NetworkPathSnapshot
    @ObservationIgnored private let checkSpace: (Int64) throws -> Void
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let sleepUntil: (Date) async throws -> Void
    @ObservationIgnored private let logFailure: (String, String) -> Void
    @ObservationIgnored private var readItems: (() throws -> [Item])?
    @ObservationIgnored private var containsItem: ((Item) throws -> Bool)?
    @ObservationIgnored private var attempts: [String: (total: Int, failures: Int)] = [:]
    @ObservationIgnored private var deadlines: [String: Date] = [:]
    @ObservationIgnored private var alarm: Task<Void, Never>?
    @ObservationIgnored private(set) var nextWakeDate: Date?
    @ObservationIgnored private var reconsiderNetwork = false
    @ObservationIgnored private var reconsiderAccount = false
    @ObservationIgnored private var active = false
    @ObservationIgnored private var isRunning = false
    @ObservationIgnored private var needsRerun = false
    @ObservationIgnored private var compacting: Set<String> = []
    var accountAvailable: Bool?
    var importComplete = false

    init(
        remote: any LibraryFileRemote, defaults: UserDefaults = .standard,
        policy: @escaping () -> LargeTransferPolicy = { .wifiOnly },
        path: @escaping () -> NetworkPathSnapshot = { NetworkPathObserver.shared.snapshot },
        checkSpace: @escaping (Int64) throws -> Void = ResourceGuard.requireFreeStorage,
        now: @escaping () -> Date = Date.init,
        sleepUntil: @escaping (Date) async throws -> Void = { try await Task.sleep(for: .seconds(max(0, $0.timeIntervalSinceNow))) },
        logFailure: @escaping (String, String) -> Void = { name, code in
            AppLog.persistence.atError.error("file sync: \(name, privacy: .public) failed code=\(code, privacy: .public)")
        }
    ) {
        self.remote = remote
        self.history = LibraryFileHistory(defaults: defaults)
        self.policy = policy
        self.path = path
        self.checkSpace = checkSpace
        self.now = now
        self.sleepUntil = sleepUntil
        self.logFailure = logFailure
    }

    func setActive(_ active: Bool) {
        self.active = active
        if active {
            reconsiderAccount = true
            reconsiderNetwork = true
        }
        scheduleWake()
    }

    private func scheduleWake() {
        let canWake = active && readItems != nil && !isRunning
        let due = canWake ? deadlines.filter { transfers[$0.key] == nil && !compacting.contains($0.key) }.values.min() : nil
        guard due != nextWakeDate else { return }
        alarm?.cancel()
        nextWakeDate = due
        guard let due else { alarm = nil; return }
        alarm = Task { [weak self, sleepUntil] in
            do { try await sleepUntil(due) } catch { return }
            guard !Task.isCancelled, let self else { return }
            nextWakeDate = nil
            await runPasses()
        }
    }

    func accountChanged() { reconsiderAccount = true }

    func networkChanged() {
        reconsiderNetwork = true
        let snapshot = path()
        guard !snapshot.isConnected || policy().blocks(snapshot) else { return }
        for task in transfers.values { task.cancel() }
    }

    func sync(context: ModelContext) async {
        readItems = { try Self.items(in: context) }
        containsItem = { try $0.exists(in: context) }
        await bindUntransferredFiles(in: context)
        await runPasses()
    }

    // A user can delete a queued file while the first transfer is still running.
    private func bindUntransferredFiles(in context: ModelContext) async {
        guard importComplete, accountAvailable == true,
              let items = try? Self.items(in: context) else { return }
        let names = Set(items.map(\.fileName)).subtracting(history.synced).subtracting(history.accounts.keys)
        guard !names.isEmpty, let account = await remote.accountID(),
              importComplete, accountAvailable == true,
              let current = try? Self.items(in: context), current == items else { return }

        // Re-read the bindings after the await so concurrent transfers take precedence.
        var owners = history.accounts
        for name in names.subtracting(history.synced) where owners[name] == nil { owners[name] = account }
        history.accounts = owners
    }

    func reconcile(_ items: [Item]) async {
        let names = Set(items.map(\.fileName))
        readItems = { items }
        containsItem = { names.contains($0.fileName) }
        await runPasses()
    }

    private func runPasses() async {
        guard !isRunning else { needsRerun = true; return }
        isRunning = true
        defer { isRunning = false; scheduleWake() }
        repeat {
            needsRerun = false
            guard let readItems, let items = try? readItems() else {
                // A locked store must wait for an external signal, not re-arm an expired alarm.
                deadlines = deadlines.filter { $0.value > now() }
                return
            }
            await runPass(items)
        } while needsRerun
    }

    private func runPass(_ items: [Item]) async {
        let synced = history.synced
        let live = Set(items.map(\.fileName))
        states = states.filter { name, state in
            guard live.contains(name) else { return false }
            switch state {
            case .waitingForAccount: return !reconsiderAccount
            case .waitingForNetwork, .waitingForWiFi: return !reconsiderNetwork
            default: return true
            }
        }
        reconsiderAccount = false
        reconsiderNetwork = false
        let ready = Set(items.filter(\.isReady).map(\.fileName))
        deadlines = deadlines.filter { ready.contains($0.key) }
        attempts = attempts.filter { live.contains($0.key) }
        await reconcileDeletions(synced: synced, live: live)

        var pending: [Item] = []
        for item in items where item.isReady {
            let name = item.fileName
            guard transfers[name] == nil, !compacting.contains(name) else { continue }
            let here = FileManager.default.fileExists(atPath: item.kind.localURL(fileName: name).path)
            if here && synced.contains(name) {
                resetBackoff(name)
                states[name] = .backedUp
                continue
            }
            guard canAttempt(name) else { continue }
            states[name] = here ? .waitingToUpload : .notOnThisDevice
            pending.append(item)
        }
        for item in pending {
            if needsRerun { break }
            // Playback or compaction may have started while the preceding file was transferring.
            guard states[item.fileName] != .backedUp, canAttempt(item.fileName) else { continue }
            _ = try? await transfer(item, userInitiated: false)
        }
    }

    private func canAttempt(_ name: String) -> Bool {
        if compacting.contains(name) || transfers[name] != nil { return false }
        if let due = deadlines[name], due > now() { return false }
        switch states[name] {
        case .waitingForAccount, .waitingForWiFi, .waitingForNetwork, .failed: return false
        default: return true
        }
    }

    func retry(_ item: Item, context: ModelContext? = nil) async {
        resetBackoff(item.fileName)
        states[item.fileName] = nil
        // A button can outlive its row. Reconcile the live store, including before the first foreground pass.
        if let context { await sync(context: context) } else { await runPasses() }
    }

    func fetchNow(_ item: Item) async throws -> Bool {
        if FileManager.default.fileExists(atPath: item.kind.localURL(fileName: item.fileName).path) { return true }
        return try await transfer(item, userInitiated: true)
    }

    private func transfer(_ item: Item, userInitiated: Bool) async throws -> Bool {
        let name = item.fileName
        if let task = transfers[name] { return try await task.value }
        let task = Task {
            defer { transfers[name] = nil; scheduleWake() }
            guard item.isReady, try containsItem?(item) != false else { return false }
            return try await runTransfer(item, userInitiated: userInitiated)
        }
        transfers[name] = task
        return try await task.value
    }
}

extension LibraryFileSync {
    private func transferAccount(_ name: String) async -> String? {
        guard let account = await remote.accountID(), accountAvailable != false else { return nil }
        if let previous = history.accounts[name] { return previous == account ? account : nil }
        // Bind new names before sending: a delete can commit during upload.
        // A pre-upgrade synced name must first pass the positive metadata probe.
        if !history.synced.contains(name) { history.accounts[name] = account }
        return account
    }

    private func runTransfer(_ item: Item, userInitiated: Bool) async throws -> Bool {
        let name = item.fileName
        let local = item.kind.localURL(fileName: name)
        let upload = FileManager.default.fileExists(atPath: local.path)
        if upload && (userInitiated || history.synced.contains(name)) { return true }
        if upload && compacting.contains(name) { return false }

        deadlines[name] = nil
        if accountAvailable == false { states[name] = .waitingForAccount; return false }
        let snapshot = path()
        if !snapshot.isKnown || !snapshot.isConnected { states[name] = .waitingForNetwork; return false }
        let policy = policy()
        if policy.blocks(snapshot) { states[name] = .waitingForWiFi; return false }

        guard let account = await transferAccount(name) else { states[name] = .waitingForAccount; return false }
        guard try containsItem?(item) != false else { return false }
        let token = UUID()
        progressTokens[name] = token
        defer { progressTokens[name] = nil }
        let options = LibraryTransferOptions(allowsCellular: policy.allowsExpensiveAccess, userInitiated: userInitiated) { fraction in
            guard self.progressTokens[name] == token else { return }
            self.states[name] = upload ? .uploading(fraction) : .downloading(fraction)
        }
        var sent = false
        do {
            if upload {
                states[name] = .uploading(nil)
                let confirmed = history.uncertain.contains(name) ? try await remote.exists(fileName: name, options: options) : false
                if !confirmed {
                    try Task.checkCancellation()
                    history.uncertain.insert(name)
                    sent = true
                    try await remote.upload(fileName: name, from: local, options: options)
                    sent = false // Subsequent local errors must retain the confirmed remote write in the journal.
                }
            } else {
                states[name] = .downloading(nil)
                try await Self.removeAbandonedPartial(at: local)
                try checkSpace(RecordingStorageMonitor.safetyReserveBytes)
                guard let asset = try await remote.download(fileName: name, options: options) else {
                    return deferAttempt(name, error: nil, waiting: .notOnThisDevice)
                }
                guard try containsItem?(item) != false else { return false }
                let size = try asset.resourceValues(forKeys: [.fileSizeKey]).fileSize
                guard let size else { throw CocoaError(.fileReadUnknown) }
                try checkSpace(Int64(size) + RecordingStorageMonitor.safetyReserveBytes)
                try await Self.install(asset, item: item)
            }
            // A transfer crossing an account switch cannot establish ownership.
            guard await remote.accountID() == account else {
                states[name] = .waitingForAccount
                return false
            }
            // Even if the row vanished during install, preserve the confirmed copy.
            if history.accounts[name] == nil { history.accounts[name] = account }
            history.synced.insert(name)
            if history.uncertain.contains(name) { history.uncertain.remove(name) }
            guard try containsItem?(item) != false else {
                needsRerun = true
                return false
            }
            resetBackoff(name)
            states[name] = .backedUp
            return true
        } catch {
            return try handle(error, name: name, sent: sent)
        }
    }

    private func handle(_ error: Error, name: String, sent: Bool) throws -> Bool {
        logFailure(name, error.publicLogCode)
        let snapshot = path()
        let blocked = policy().blocks(snapshot)
        let outcome = LibraryTransferOutcome.classify(error, uploadSent: sent, policyBlocked: blocked)
        if sent && outcome != .unknownOutcome { history.uncertain.remove(name) }
        switch outcome {
        case .waitingForAccount: states[name] = .waitingForAccount
        case .waitingForNetwork: states[name] = blocked ? .waitingForWiFi : .waitingForNetwork
        case .unknownOutcome, .retryLater:
            if blocked { states[name] = .waitingForWiFi; return false }
            if !snapshot.isKnown || !snapshot.isConnected {
                states[name] = .waitingForNetwork
                return false
            }
            return deferAttempt(name, error: error, waiting: .waitingToRetry)
        case .failed(let reason):
            let failure: Error = reason == .quota
                ? AppError.resourceUnavailable(NSLocalizedString("sync.file.quota", comment: "iCloud storage full"))
                : ResourceGuard.appErrorIfResourceFailure(error) ?? error
            states[name] = .failed(reason: failure.localizedDescription, retryable: reason != .quota)
            throw failure
        }
        return false
    }

    private func deferAttempt(_ name: String, error: Error?, waiting: LibraryFileState) -> Bool {
        // Missing assets advance the polling interval without spending the transfer-error budget.
        var count = attempts[name] ?? (total: 0, failures: 0)
        count.total += 1
        if error != nil { count.failures += 1 }
        attempts[name] = count
        if error != nil && count.failures >= 8 {
            let reason = NSLocalizedString("sync.file.retry_exhausted", comment: "Retry to resume file sync")
            states[name] = .failed(reason: reason, retryable: true)
            return false
        }
        deadlines[name] = now().addingTimeInterval(LibraryTransferOutcome.delay(attempt: count.total, error: error))
        states[name] = waiting
        return false
    }

    private func resetBackoff(_ name: String) {
        attempts[name] = nil
        deadlines[name] = nil
    }

    var protectedUploads: Set<String> {
        history.uncertain.union(states.compactMap { if case .uploading = $0.value { $0.key } else { nil } })
    }

    func beginCompaction(_ name: String) -> Bool {
        guard !protectedUploads.contains(name) else { return false }
        return compacting.insert(name).inserted
    }

    func endCompaction(_ name: String) {
        compacting.remove(name)
        Task { await runPasses() }
    }

    @concurrent private static func removeAbandonedPartial(at local: URL) async throws {
        let partial = local.appendingPathExtension("download")
        do {
            try FileManager.default.removeItem(at: partial)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            return
        }
    }

    /// An unreadable store cannot be reconciled, even with a pending delete.
    static func items(in context: ModelContext) throws -> [Item] {
        let recordings = try context.fetch(FetchDescriptor<Recording>())
        let photos = try context.fetch(FetchDescriptor<MeetingPhoto>())
        let attachments = try context.fetch(FetchDescriptor<MeetingAttachment>())
        return recordings.map { Item(kind: .recording, fileName: $0.fileName, isReady: $0.captureState == .ready) }
            + photos.map { Item(kind: .photo, fileName: $0.fileName, isReady: true) }
            + attachments.map { Item(kind: .attachment, fileName: $0.fileName, isReady: true) }
    }

    @concurrent private static func install(_ source: URL, item: Item) async throws {
        let destination = try item.kind.ensureDirectory().appendingPathComponent(item.fileName)
        let partial = destination.appendingPathExtension("download")
        let files = FileManager.default
        defer { try? files.removeItem(at: partial) }
        try files.copyItem(at: source, to: partial)
        try RecordingProtection.applyAndVerify(to: partial)
        // Same-directory rename publishes the whole file in one step.
        try files.moveItem(at: partial, to: destination)
    }

    static func syncedFiles(in defaults: UserDefaults) -> Set<String> {
        LibraryFileHistory(defaults: defaults).synced
    }

    static func forgetSyncedFiles(in defaults: UserDefaults = .standard) {
        let history = LibraryFileHistory(defaults: defaults)
        history.reset()
        defaults.removeObject(forKey: "librarySync.retryDates")
    }
}

extension LibraryFileSync {
    private var canDelete: Bool {
        let snapshot = path()
        return accountAvailable == true && importComplete && snapshot.isKnown && snapshot.isConnected && !Task.isCancelled
    }

    private func reconcileDeletions(synced: Set<String>, live: Set<String>) async {
        let pending = history.pending
        let owners = history.accounts
        var absent = synced.union(pending).subtracting(live)
        let legacy = synced.intersection(live).subtracting(owners.keys)
        guard !pending.isEmpty || !absent.isEmpty || !legacy.isEmpty, canDelete,
              let account = await remote.accountID(), canDelete else { return }

        // A restored row supersedes its old deletion intent. Re-read after
        // the account lookup in case the row changed while we waited.
        if !pending.isEmpty {
            guard let current = try? readItems?() else { return }
            let restored = pending.intersection(current.map(\.fileName)).filter { owners[$0] == account }
            if !restored.isEmpty {
                history.cancelPendingDeletes(restored)
                absent.subtract(restored)
            }
        }

        let options = LibraryTransferOptions(allowsCellular: policy().allowsExpensiveAccess, userInitiated: false) { _ in }
        // Upgrade: bind an old synced name only after observing its record here.
        for name in legacy {
            guard canDelete, !needsRerun else { return }
            if (try? await remote.exists(fileName: name, options: options)) == true,
               await remote.accountID() == account, canDelete {
                history.accounts[name] = account
            }
        }

        let candidates = absent.filter { owners[$0] == account && transfers[$0] == nil && !compacting.contains($0) }
        let requested = candidates.intersection(pending)
        var removed = Set<String>()
        if !requested.isEmpty {
            removed = await remote.delete(fileNames: requested.sorted()) {
                await self.remote.accountID() == account && self.canDelete && !self.needsRerun
            }
        }
        for name in candidates.subtracting(pending) {
            guard canDelete, !needsRerun else { return }
            // Network errors and unknown outcomes are not an affirmative "missing".
            if (try? await remote.exists(fileName: name, options: options)) == false {
                removed.insert(name)
            }
        }

        // A store import, account change or disconnect can race any of the awaits.
        guard !removed.isEmpty, await remote.accountID() == account, canDelete, !needsRerun,
              let current = try? readItems?() else { return }
        removed.subtract(current.map(\.fileName))
        // Clearing the app's iCloud data also removes every row and asset.
        // Forget those sync receipts but keep the local originals for recovery.
        for name in removed where !current.isEmpty || pending.contains(name) {
            AudioFileStore.delete(fileName: name)
            PhotoFileStore.delete(fileName: name)
            AttachmentFileStore.delete(fileName: name)
        }
        history.forget(removed)
    }
}
