//
//  LibrarySyncStatus+CloudKit.swift
//  Kurn
//
//  Adapter: feeds `LibrarySyncStatus` from CloudKit's own notifications and
//  account check, which need an iCloud account no test runner has. The phase
//  they produce is decided (and tested) in `LibrarySyncStatus`.
//

import CloudKit
import CoreData
import Foundation

extension LibrarySyncStatus {
    /// Starts listening; a no-op when sync is off.
    func start() {
        guard isEnabled, observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: NSPersistentCloudKitContainer.eventChangedNotification, object: nil, queue: nil
        ) { [weak self] note in
            guard let event = note.userInfo?[NSPersistentCloudKitContainer.eventNotificationUserInfoKey]
                as? NSPersistentCloudKitContainer.Event else { return }
            let id = event.identifier, ended = event.endDate, ok = event.succeeded
            let isImport = event.type == .import
            Task { @MainActor in self?.record(id: id, isImport: isImport, endedAt: ended, succeeded: ok) }
        })
        observers.append(center.addObserver(forName: .CKAccountChanged, object: nil, queue: nil) { [weak self] _ in
            Task { @MainActor in await self?.refreshAccount() }
        })
        Task { await refreshAccount() }
    }

    func refreshAccount() async {
        let status = try? await CKContainer(identifier: LibrarySync.containerIdentifier).accountStatus()
        setAccountAvailable(status == .available)
    }
}
