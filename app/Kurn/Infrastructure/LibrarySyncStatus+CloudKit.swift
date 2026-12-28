//
//  LibrarySyncStatus+CloudKit.swift
//  Kurn
//
//  CloudKit notification and account adapter for LibrarySyncStatus.
//

import CloudKit
import CoreData
import Foundation

extension LibrarySyncStatus {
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
            Task { @MainActor in
                self?.setAccountAvailable(nil)
                self?.fileSync?.importComplete = false
                await self?.refreshAccount()
                self?.accountChanged()
            }
        })
        Task { await refreshAccount() }
    }

    func refreshAccount() async {
        let status = try? await CKContainer(identifier: LibrarySync.containerIdentifier).accountStatus()
        setAccountAvailable(status == nil || status == .couldNotDetermine ? nil : status == .available)
    }
}
