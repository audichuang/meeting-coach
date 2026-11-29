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
        case syncing(downloads: Int)
        case synced(Date)
        case failed
    }

    let isEnabled: Bool
    let fileSync: LibraryFileSync?
    private(set) var accountAvailable: Bool?
    private(set) var activity = LibrarySyncActivity()
    @ObservationIgnored private let onImportFinished: @MainActor () -> Void
    @ObservationIgnored var observers: [NSObjectProtocol] = []

    init(isEnabled: Bool, fileSync: LibraryFileSync?, onImportFinished: @escaping @MainActor () -> Void = {}) {
        self.isEnabled = isEnabled
        self.fileSync = fileSync
        self.onImportFinished = onImportFinished
    }

    var phase: Phase {
        Self.phase(
            isEnabled: isEnabled,
            accountAvailable: accountAvailable,
            activity: activity,
            downloads: fileSync?.downloading.count ?? 0
        )
    }

    static func phase(isEnabled: Bool, accountAvailable: Bool?, activity: LibrarySyncActivity, downloads: Int) -> Phase {
        guard isEnabled else { return .off }
        if accountAvailable == false { return .noAccount }
        if !activity.running.isEmpty || downloads > 0 { return .syncing(downloads: downloads) }
        if activity.lastFailed { return .failed }
        if let lastSuccess = activity.lastSuccess { return .synced(lastSuccess) }
        return .waiting
    }

    func record(id: UUID, isImport: Bool, endedAt: Date?, succeeded: Bool) {
        activity.record(id: id, endedAt: endedAt, succeeded: succeeded)
        // Rows from another device have landed; their files can follow now.
        if isImport, endedAt != nil, succeeded { onImportFinished() }
    }

    func setAccountAvailable(_ available: Bool) {
        accountAvailable = available
    }
}
