//
//  LibrarySyncStatus.swift
//  Kurn
//
//  What the UI says about iCloud sync, so the owner can tell whether the
//  library on this device is current. SwiftData mirrors through
//  `NSPersistentCloudKitContainer`, which announces every setup, import and
//  export as an event; those, the iCloud account state and the files
//  `LibraryFileSync` is fetching are folded into one `Phase`.
//

import Foundation
import Observation

/// The running and finished CloudKit events, reduced to what the phase needs.
struct LibrarySyncActivity: Equatable, Sendable {
    private(set) var running: Set<UUID> = []
    private(set) var lastSuccess: Date?
    private(set) var lastFailed = false

    mutating func record(id: UUID, endedAt: Date?, succeeded: Bool) {
        guard let endedAt else {
            running.insert(id)
            return
        }
        running.remove(id)
        if succeeded {
            lastSuccess = max(lastSuccess ?? endedAt, endedAt)
            lastFailed = false
        } else {
            lastFailed = true
        }
    }
}

@MainActor
@Observable
final class LibrarySyncStatus {
    enum Phase: Equatable {
        case off
        case noAccount
        case waiting
        case syncing
        case files(LibraryFileActivity, Int)
        case synced(Date)
        case failed
    }

    let isEnabled: Bool
    let fileSync: LibraryFileSync?
    private(set) var accountAvailable: Bool?
    private var imports: Set<UUID> = []
    private(set) var activity = LibrarySyncActivity()
    @ObservationIgnored private let onSyncRequested: @MainActor () -> Void
    @ObservationIgnored var observers: [NSObjectProtocol] = []

    init(isEnabled: Bool, fileSync: LibraryFileSync?, onSyncRequested: @escaping @MainActor () -> Void = {}) {
        self.isEnabled = isEnabled
        self.fileSync = fileSync
        self.onSyncRequested = onSyncRequested
    }

    #if DEBUG
    var screenshotStates: [String: LibraryFileState] = [:]
    #endif

    var fileStates: [String: LibraryFileState] {
        #if DEBUG
        if !screenshotStates.isEmpty { return screenshotStates }
        #endif
        return fileSync?.states ?? [:]
    }

    var phase: Phase {
        Self.phase(
            isEnabled: isEnabled,
            accountAvailable: accountAvailable,
            activity: activity,
            files: fileStates.values
        )
    }

    static func phase(isEnabled: Bool, accountAvailable: Bool?, activity: LibrarySyncActivity, files: some Sequence<LibraryFileState>) -> Phase {
        guard isEnabled else { return .off }
        if accountAvailable == false { return .noAccount }
        let summary = LibraryFileActivity.summary(files)
        if let (group, count) = summary, group == .failed { return .files(group, count) }
        if activity.lastFailed { return .failed }
        if let (group, count) = summary { return .files(group, count) }
        if !activity.running.isEmpty { return .syncing }
        if let lastSuccess = activity.lastSuccess { return .synced(lastSuccess) }
        return .waiting
    }

    func record(id: UUID, isImport: Bool, endedAt: Date?, succeeded: Bool) {
        activity.record(id: id, endedAt: endedAt, succeeded: succeeded)
        // Rows from another device have landed; their files can follow now.
        guard isImport else { return }
        if endedAt == nil { imports.insert(id) } else { imports.remove(id) }
        fileSync?.importComplete = endedAt != nil && succeeded && imports.isEmpty
        if endedAt != nil, succeeded { onSyncRequested() }
    }

    func accountChanged() {
        fileSync?.accountChanged()
        onSyncRequested()
    }

    func setAccountAvailable(_ available: Bool?) {
        accountAvailable = available
        fileSync?.accountAvailable = available
    }
}
