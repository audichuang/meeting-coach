//
//  LibrarySyncStatusTests.swift
//  KurnTests
//
//  What the sync line says, from CloudKit events, the account and downloads.
//

import Foundation
import Testing
@testable import Kurn

@MainActor
struct LibrarySyncStatusTests {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func offWhenSyncIsOff() {
        #expect(LibrarySyncStatus.phase(isEnabled: false, accountAvailable: false, activity: .init(), downloads: 3) == .off)
    }

    @Test func noAccountOutranksEverythingElse() {
        var activity = LibrarySyncActivity()
        activity.record(id: UUID(), endedAt: nil, succeeded: false)
        #expect(LibrarySyncStatus.phase(isEnabled: true, accountAvailable: false, activity: activity, downloads: 1) == .noAccount)
    }

    @Test func waitingUntilTheFirstEventFinishes() {
        #expect(LibrarySyncStatus.phase(isEnabled: true, accountAvailable: nil, activity: .init(), downloads: 0) == .waiting)
    }

    @Test func runningEventsAndDownloadsReadAsSyncing() {
        var activity = LibrarySyncActivity()
        activity.record(id: UUID(), endedAt: nil, succeeded: false)
        #expect(LibrarySyncStatus.phase(isEnabled: true, accountAvailable: true, activity: activity, downloads: 0) == .syncing(downloads: 0))
        #expect(LibrarySyncStatus.phase(isEnabled: true, accountAvailable: true, activity: .init(), downloads: 2) == .syncing(downloads: 2))
    }

    @Test func aFinishedEventEndsSyncingAndRecordsWhen() {
        var activity = LibrarySyncActivity()
        let id = UUID()
        activity.record(id: id, endedAt: nil, succeeded: false)
        activity.record(id: id, endedAt: t0, succeeded: true)
        #expect(activity.running.isEmpty)
        #expect(LibrarySyncStatus.phase(isEnabled: true, accountAvailable: true, activity: activity, downloads: 0) == .synced(t0))
    }

    @Test func aFailureShowsUntilTheNextSuccess() {
        var activity = LibrarySyncActivity()
        activity.record(id: UUID(), endedAt: t0, succeeded: false)
        #expect(LibrarySyncStatus.phase(isEnabled: true, accountAvailable: true, activity: activity, downloads: 0) == .failed)
        activity.record(id: UUID(), endedAt: t0.addingTimeInterval(60), succeeded: true)
        #expect(LibrarySyncStatus.phase(isEnabled: true, accountAvailable: true, activity: activity, downloads: 0)
            == .synced(t0.addingTimeInterval(60)))
    }

    @Test func aFinishedImportFetchesFiles() {
        var imports = 0
        let status = LibrarySyncStatus(isEnabled: true, fileSync: nil, onImportFinished: { imports += 1 })
        let id = UUID()
        status.record(id: id, isImport: true, endedAt: nil, succeeded: false)
        status.record(id: id, isImport: true, endedAt: t0, succeeded: true)
        status.record(id: UUID(), isImport: false, endedAt: t0, succeeded: true)
        status.record(id: UUID(), isImport: true, endedAt: t0, succeeded: false)
        status.setAccountAvailable(true)
        #expect(imports == 1)
        #expect(status.phase == .failed)
    }
}
