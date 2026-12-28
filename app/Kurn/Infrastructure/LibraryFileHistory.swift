import Foundation

/// File names are immutable. A name without a known account is never evidence for deletion.
struct LibraryFileHistory {
    let defaults: UserDefaults
    static let syncedFilesKey = "librarySync.syncedFiles"

    var synced: Set<String> {
        get { names(Self.syncedFilesKey) }
        nonmutating set { defaults.set(newValue.sorted(), forKey: Self.syncedFilesKey) }
    }

    var uncertain: Set<String> {
        get { names("librarySync.uncertainUploads") }
        nonmutating set { defaults.set(newValue.sorted(), forKey: "librarySync.uncertainUploads") }
    }

    var accounts: [String: String] {
        get { defaults.dictionary(forKey: "librarySync.fileAccounts") as? [String: String] ?? [:] }
        nonmutating set { defaults.set(newValue, forKey: "librarySync.fileAccounts") }
    }

    private(set) var pending: Set<String> {
        get { names("librarySync.pendingDeletes") }
        nonmutating set { defaults.set(newValue.sorted(), forKey: "librarySync.pendingDeletes") }
    }

    private(set) var seenInEmptyLibrary: Set<String> {
        get { names("librarySync.seenInEmptyLibrary") }
        nonmutating set { defaults.set(newValue.sorted(), forKey: "librarySync.seenInEmptyLibrary") }
    }

    /// Clearing iCloud can remove all rows and assets. Keep the receipts during
    /// a partial import, even across launches, until each row returns or its loss is confirmed.
    func observeRows(_ live: Set<String>) {
        let previous = seenInEmptyLibrary
        let updated = live.isEmpty ? synced.subtracting(pending) : previous.subtracting(live)
        if updated != previous { seenInEmptyLibrary = updated }
    }

    private func names(_ key: String) -> Set<String> {
        Set(defaults.stringArray(forKey: key) ?? [])
    }

    /// Only called for committed, explicit local deletes. Never adopt an unknown
    /// account from a later launch to complete a delete.
    func enqueue(_ fileNames: [String]) {
        let owners = accounts
        pending.formUnion(fileNames.filter { owners[$0] != nil })
    }

    func cancelPendingDeletes(_ restored: Set<String>) {
        pending.subtract(restored)
    }

    func reset() {
        synced = []
        uncertain = []
        pending = []
        seenInEmptyLibrary = []
        accounts = [:]
    }

    func forget(_ removed: Set<String>) {
        guard !removed.isEmpty else { return }
        synced.subtract(removed)
        uncertain.subtract(removed)
        pending.subtract(removed)
        seenInEmptyLibrary.subtract(removed)
        accounts = accounts.filter { !removed.contains($0.key) }
    }
}
