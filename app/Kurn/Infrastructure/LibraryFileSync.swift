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
//  A pass reconciles against `syncedFiles`, the names this device has already
//  uploaded or downloaded: a device that has a file nobody has synced yet
//  uploads it, a device missing one downloads it, and a synced name whose
//  row is gone was deleted (here or on another device), so its remote record
//  and local copy go too. Many views build their own `MeetingLibrary`, so
//  deletes are found by this reconciliation rather than by a delete hook.
//

import Foundation
import KurnCore
import Observation
import SwiftData

/// The remote half, injected so the reconciliation is testable without iCloud.
protocol LibraryFileRemote: Sendable {
    func upload(fileName: String, from url: URL, options: LibraryTransferOptions) async throws
    func exists(fileName: String, options: LibraryTransferOptions) async throws -> Bool
    /// A local copy of the remote file, or nil when no device has uploaded it yet.
    func download(fileName: String, options: LibraryTransferOptions) async throws -> URL?
    /// Returns the names that are no longer on the remote (deleted now or already gone).
    func delete(fileNames: [String]) async -> Set<String>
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
        var fileSize: Int64 = 0
    }

    static let syncedFilesKey = "librarySync.syncedFiles"

    private static let uncertainUploadsKey = "librarySync.uncertainUploads"
    private static let retryDatesKey = "librarySync.retryDates"
    private(set) var states: [String: LibraryFileState] = [:]
    @ObservationIgnored private var transfers: [String: Task<Bool, Error>] = [:]
    @ObservationIgnored private var progressTokens: [String: UUID] = [:]
    @ObservationIgnored private let remote: any LibraryFileRemote
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let policy: () -> LargeTransferPolicy
    @ObservationIgnored private let path: () -> NetworkPathSnapshot
    @ObservationIgnored private let checkSpace: (Int64) throws -> Void
    @ObservationIgnored private let sleep: (TimeInterval) async throws -> Void
    @ObservationIgnored private var isRunning = false
    @ObservationIgnored private var needsRerun = false

    init(
        remote: any LibraryFileRemote, defaults: UserDefaults = .standard,
        policy: @escaping () -> LargeTransferPolicy = { .wifiOnly },
        path: @escaping () -> NetworkPathSnapshot = { NetworkPathObserver.shared.snapshot },
        checkSpace: @escaping (Int64) throws -> Void = ResourceGuard.requireFreeStorage,
        sleep: @escaping (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    ) {
        self.remote = remote
        self.defaults = defaults
        self.policy = policy
        self.path = path
        self.checkSpace = checkSpace
        self.sleep = sleep
    }

    /// Every file a row in `context` refers to. Throws rather than returning an
    /// empty list when the store cannot be read: an empty list would read as
    /// "everything was deleted" and remove every synced file.
    static func items(in context: ModelContext) throws -> [Item] {
        let recordings = try context.fetch(FetchDescriptor<Recording>())
        let photos = try context.fetch(FetchDescriptor<MeetingPhoto>())
        let attachments = try context.fetch(FetchDescriptor<MeetingAttachment>())
        return recordings.map { Item(kind: .recording, fileName: $0.fileName, isReady: $0.captureState == .ready, fileSize: $0.fileSize) }
            + photos.map { Item(kind: .photo, fileName: $0.fileName, isReady: true) }
            + attachments.map { Item(kind: .attachment, fileName: $0.fileName, isReady: true, fileSize: $0.fileSize) }
    }

    /// Runs one pass over the store; a request while a pass is running queues
    /// one more pass, so rows imported mid-pass are not left waiting for the
    /// next activation.
    func sync(context: ModelContext) async {
        guard !isRunning else {
            needsRerun = true
            return
        }
        isRunning = true
        defer { isRunning = false }
        repeat {
            needsRerun = false
            guard let items = try? Self.items(in: context) else { return }
            await reconcile(items)
        } while needsRerun
    }

    func reconcile(_ items: [Item]) async {
        let synced = Self.syncedFiles(in: defaults)
        let live = Set(items.map(\.fileName))
        states = states.filter { live.contains($0.key) }
        let deadlines = retryDates
        if !Set(deadlines.keys).isSubset(of: live) {
            retryDates = deadlines.filter { live.contains($0.key) }
        }
        let uncertain = uncertainUploads
        var pending: [Item] = []
        for item in items where item.isReady {
            let name = item.fileName
            guard transfers[name] == nil else { continue }
            let here = FileManager.default.fileExists(atPath: item.kind.localURL(fileName: name).path)
            if here && synced.contains(name) {
                states[name] = .backedUp
                continue
            }
            if case .failed(_, false) = states[name] { continue }
            states[name] = here ? .waitingToUpload : .notOnThisDevice
            pending.append(item)
        }
        let gone = synced.union(uncertain).subtracting(live)
        if !gone.isEmpty {
            let removed = await remote.delete(fileNames: gone.sorted())
            for name in gone {
                AudioFileStore.delete(fileName: name) // also drops its enhanced copy and capture journal
                try? FileManager.default.removeItem(at: Kind.photo.localURL(fileName: name))
                try? FileManager.default.removeItem(at: Kind.attachment.localURL(fileName: name))
            }
            uncertainUploads.subtract(removed)
            Self.save(Self.syncedFiles(in: defaults).subtracting(removed), in: defaults)
        }
        for item in pending {
            if states[item.fileName] == .backedUp { continue }
            _ = try? await transfer(item, userInitiated: false)
        }
    }

    func fetchNow(_ item: Item) async throws -> Bool {
        if FileManager.default.fileExists(atPath: item.kind.localURL(fileName: item.fileName).path) { return true }
        return try await transfer(item, userInitiated: true)
    }

    func retry(_ item: Item) async {
        _ = try? await transfer(item, userInitiated: false)
    }

    private func transfer(_ item: Item, userInitiated: Bool) async throws -> Bool {
        let name = item.fileName
        if let task = transfers[name] { return try await task.value }
        let task = Task {
            defer { transfers[name] = nil }
            return try await runTransfer(item, userInitiated: userInitiated)
        }
        transfers[name] = task
        return try await task.value
    }

    private func runTransfer(_ item: Item, userInitiated: Bool) async throws -> Bool {
        let name = item.fileName
        let local = item.kind.localURL(fileName: name)
        let upload = FileManager.default.fileExists(atPath: local.path)
        guard item.isReady else { return false }
        if upload, Self.syncedFiles(in: defaults).contains(name) {
            states[name] = .backedUp
            return true
        }
        try await respectRetryDeadline(for: name)
        var attempt = 0
        while true {
            let policy = policy()
            do {
                try policy.validate(path())
            } catch {
                states[name] = .waitingForWiFi
                throw error
            }
            let token = UUID()
            progressTokens[name] = token
            defer { progressTokens[name] = nil }
            let options = LibraryTransferOptions(allowsCellular: policy.allowsExpensiveAccess, userInitiated: userInitiated) { fraction in
                guard self.progressTokens[name] == token else { return }
                self.states[name] = upload ? .uploading(fraction) : .downloading(fraction)
            }
            do {
                if upload {
                    states[name] = .uploading(nil)
                    try await uploadFile(name, local: local, options: options)
                } else {
                    states[name] = .downloading(nil)
                    try checkSpace(Self.downloadHeadroom(fileSize: item.fileSize))
                    guard let url = try await remote.download(fileName: name, options: options) else {
                        states[name] = .notOnThisDevice
                        return false
                    }
                    try await Self.install(url, item: item)
                }
                markSynced(name)
                if uncertainUploads.contains(name) { uncertainUploads.remove(name) }
                states[name] = .backedUp
                return true
            } catch {
                progressTokens[name] = nil
                let decision = LibraryTransferRetry.decision(for: error, attempt: attempt)
                if case .retry = decision, policy.blocks(path()) {
                    states[name] = .waitingForWiFi
                    throw AppError.networkPolicyRestricted
                }
                var retryable = false
                var failure: Error = ResourceGuard.appErrorIfResourceFailure(error) ?? error
                switch decision {
                case let .retry(delay, _):
                    retryable = true
                    retryDates[name] = Date().addingTimeInterval(delay)
                    if attempt < 2 {
                        states[name] = upload ? .waitingToUpload : .notOnThisDevice
                        try await sleep(delay)
                        retryDates[name] = nil
                        attempt += 1
                        continue
                    }
                case .quota:
                    failure = AppError.resourceUnavailable(NSLocalizedString("sync.file.quota", comment: "iCloud storage full"))
                case .stop:
                    retryable = ResourceGuard.appErrorIfResourceFailure(error) != nil
                }
                states[name] = .failed(reason: failure.localizedDescription, retryable: retryable)
                throw failure
            }
        }
    }

    private func respectRetryDeadline(for name: String) async throws {
        guard let deadline = retryDates[name] else { return }
        let delay = deadline.timeIntervalSinceNow
        if delay > 0 { try await sleep(delay) }
        retryDates[name] = nil
    }

    private var retryDates: [String: Date] {
        get { defaults.dictionary(forKey: Self.retryDatesKey) as? [String: Date] ?? [:] }
        set { defaults.set(newValue, forKey: Self.retryDatesKey) }
    }

    private var uncertainUploads: Set<String> {
        get { Set(defaults.stringArray(forKey: Self.uncertainUploadsKey) ?? []) }
        set { defaults.set(newValue.sorted(), forKey: Self.uncertainUploadsKey) }
    }

    private func uploadFile(_ name: String, local: URL, options: LibraryTransferOptions) async throws {
        // Journal before submission: a process death can lose even a successful response.
        if uncertainUploads.contains(name), try await remote.exists(fileName: name, options: options) { return }
        uncertainUploads.insert(name)
        do {
            try await remote.upload(fileName: name, from: local, options: options)
        } catch {
            if case .retry(_, true) = LibraryTransferRetry.decision(for: error, attempt: 0) {
                throw error
            }
            uncertainUploads.remove(name)
            throw error
        }
    }

    static func downloadHeadroom(fileSize: Int64) -> Int64 {
        // The staged CKAsset and the protected local copy coexist. Older rows may lack a size.
        let bytes = fileSize > 0 ? fileSize : 48 * 1_024 * 1_024
        let reserve = RecordingStorageMonitor.safetyReserveBytes
        return min(bytes, (Int64.max - reserve) / 2) * 2 + reserve
    }

    @concurrent private static func install(_ source: URL, item: Item) async throws {
        let destination = try item.kind.ensureDirectory().appendingPathComponent(item.fileName)
        let partial = destination.appendingPathExtension("download")
        let files = FileManager.default
        try? files.removeItem(at: partial)
        defer { try? files.removeItem(at: partial) }
        try files.copyItem(at: source, to: partial)
        try RecordingProtection.applyAndVerify(to: partial)
        // Same-directory rename publishes the whole file in one step.
        try files.moveItem(at: partial, to: destination)
    }

    private func markSynced(_ fileName: String) {
        var synced = Self.syncedFiles(in: defaults)
        synced.insert(fileName)
        Self.save(synced, in: defaults)
    }

    // MARK: - Persisted state

    static func syncedFiles(in defaults: UserDefaults) -> Set<String> {
        Set(defaults.stringArray(forKey: syncedFilesKey) ?? [])
    }

    private static func save(_ names: Set<String>, in defaults: UserDefaults) {
        defaults.set(names.sorted(), forKey: syncedFilesKey)
    }

    /// A restored or fresh store loses rows nobody deleted; without this the
    /// next pass would delete every synced file locally and in iCloud.
    static func forgetSyncedFiles(in defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: syncedFilesKey)
        defaults.removeObject(forKey: uncertainUploadsKey)
        defaults.removeObject(forKey: retryDatesKey)
    }
}
