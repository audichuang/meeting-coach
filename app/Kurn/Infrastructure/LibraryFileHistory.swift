import Foundation

/// File names are immutable. A name without a known account is never evidence for deletion.
struct LibraryFileHistory {
    let defaults: UserDefaults
    static let syncedFilesKey = "librarySync.syncedFiles"

    static var active: Self? {
        LibrarySync.enabledAtLaunch ? Self(defaults: .standard) : nil
    }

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

    private func names(_ key: String) -> Set<String> {
        Set(defaults.stringArray(forKey: key) ?? [])
    }

    /// Only called for committed, explicit local deletes. Never adopt an unknown
    /// account from a later launch to complete a delete.
    func enqueue(_ fileNames: [String]) {
        let owners = accounts
        pending.formUnion(fileNames.filter { owners[$0] != nil })
    }

    func reset() {
        synced = []
        uncertain = []
        pending = []
        accounts = [:]
    }

    func forget(_ removed: Set<String>) {
        guard !removed.isEmpty else { return }
        synced.subtract(removed)
        uncertain.subtract(removed)
        pending.subtract(removed)
        accounts = accounts.filter { !removed.contains($0.key) }
    }
}
