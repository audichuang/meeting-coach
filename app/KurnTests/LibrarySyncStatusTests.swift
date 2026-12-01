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
        #expect(LibrarySyncStatus.phase(isEnabled: false, accountAvailable: false, activity: .init(), files: [.uploading(nil)]) == .off)
    }

    @Test func noAccountOutranksEverythingElse() {
        var activity = LibrarySyncActivity()
        activity.record(id: UUID(), endedAt: nil, succeeded: false)
        #expect(LibrarySyncStatus.phase(isEnabled: true, accountAvailable: false, activity: activity, files: [.downloading(nil)]) == .noAccount)
    }

    @Test func waitingUntilTheFirstEventFinishes() {
        #expect(LibrarySyncStatus.phase(isEnabled: true, accountAvailable: nil, activity: .init(), files: []) == .waiting)
    }

    @Test func runningEventsAndDownloadsReadAsSyncing() {
        var activity = LibrarySyncActivity()
        activity.record(id: UUID(), endedAt: nil, succeeded: false)
        #expect(LibrarySyncStatus.phase(isEnabled: true, accountAvailable: true, activity: activity, files: []) == .syncing)
        #expect(LibrarySyncStatus.phase(isEnabled: true, accountAvailable: true, activity: .init(),
                                        files: [.downloading(nil), .downloading(nil)]) == .files(.downloading, 2))
    }

    @Test func aFinishedEventEndsSyncingAndRecordsWhen() {
        var activity = LibrarySyncActivity()
        let id = UUID()
        activity.record(id: id, endedAt: nil, succeeded: false)
        activity.record(id: id, endedAt: t0, succeeded: true)
        #expect(activity.running.isEmpty)
        #expect(LibrarySyncStatus.phase(isEnabled: true, accountAvailable: true, activity: activity, files: []) == .synced(t0))
    }

    @Test func aFailureShowsUntilTheNextSuccess() {
        var activity = LibrarySyncActivity()
        activity.record(id: UUID(), endedAt: t0, succeeded: false)
        #expect(LibrarySyncStatus.phase(isEnabled: true, accountAvailable: true, activity: activity, files: []) == .failed)
        activity.record(id: UUID(), endedAt: t0.addingTimeInterval(60), succeeded: true)
        #expect(LibrarySyncStatus.phase(isEnabled: true, accountAvailable: true, activity: activity, files: [])
            == .synced(t0.addingTimeInterval(60)))
    }

    @Test func badgeCountsFilesAndPrioritizesFailuresOverMetadataSuccess() throws {
        var activity = LibrarySyncActivity()
        activity.record(id: UUID(), endedAt: t0, succeeded: true)
        let failed = LibraryFileState.failed(reason: "Synthetic failure", retryable: true)
        let groups: [(LibraryFileState, LibraryFileActivity)] = [
            (failed, .failed), (.waitingToUpload, .waitingToUpload),
            (.uploading(nil), .uploading), (.downloading(0.6), .downloading), (.waitingForWiFi, .waitingForWiFi)
        ]
        for (state, group) in groups {
            let phase = LibrarySyncStatus.phase(isEnabled: true, accountAvailable: true, activity: activity,
                                                files: [.backedUp, state, state])
            #expect(phase == .files(group, 2))
            let content = try #require(LibrarySyncStatus.content(for: phase))
            #expect(content.text.contains("2"))
            #expect(content.isBusy == (group == .uploading || group == .downloading))
            #expect(content.isProblem == (group == .failed))
            #expect(state.message != nil)
        }
        #expect(LibrarySyncStatus.phase(isEnabled: true, accountAvailable: true, activity: activity,
                                        files: [.uploading(0.9), failed]) == .files(.failed, 1))
        #expect(LibraryFileState.backedUp.message == nil)
        #expect(failed.message == "Synthetic failure")
        #expect(LibraryFileState.downloading(nil).isDownloading)
        #expect(!LibraryFileState.waitingForWiFi.isDownloading)
        #expect(LibraryFileState.uploading(0.42).message?.contains("42") == true)
    }

    @Test func exportFailureOutranksQueueAndMissingSourceDoesNotBlockSynced() {
        var activity = LibrarySyncActivity()
        activity.record(id: UUID(), endedAt: t0, succeeded: false)
        #expect(LibrarySyncStatus.phase(isEnabled: true, accountAvailable: true, activity: activity, files: [.waitingToUpload]) == .failed)
        activity.record(id: UUID(), endedAt: t0, succeeded: true)
        #expect(LibrarySyncStatus.phase(isEnabled: true, accountAvailable: true, activity: activity, files: [.notOnThisDevice]) == .synced(t0))
        #expect(LibrarySyncStatus.content(for: .noAccount)?.isProblem == false)
    }

    @Test func changedAccountRequestsAnotherFilePass() {
        var passes = 0
        let status = LibrarySyncStatus(isEnabled: true, fileSync: nil, onSyncRequested: { passes += 1 })
        status.setAccountAvailable(false)
        #expect(status.phase == .noAccount)
        status.setAccountAvailable(true)
        status.accountChanged()
        #expect(passes == 1)
        #expect(status.phase == .waiting)
    }

    @Test func aFinishedImportFetchesFiles() {
        var imports = 0
        let status = LibrarySyncStatus(isEnabled: true, fileSync: nil, onSyncRequested: { imports += 1 })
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
