import Foundation

extension LibraryFileState {
    var isDownloading: Bool {
        if case .downloading = self { return true }
        return false
    }

    var message: String? {
        switch self {
        case .backedUp: return nil
        case .waitingToUpload: return NSLocalizedString("sync.file.waiting", comment: "Queued upload")
        case .waitingForWiFi: return NSLocalizedString("sync.file.wifi", comment: "Network policy")
        case .notOnThisDevice: return NSLocalizedString("sync.file.missing", comment: "Audio absent")
        case .waitingForNetwork: return NSLocalizedString("sync.file.network", comment: "Waiting for a connection")
        case .waitingForAccount: return NSLocalizedString("sync.file.account", comment: "Waiting for iCloud account")
        case .waitingToRetry: return NSLocalizedString("sync.file.deferred", comment: "Scheduled retry")
        case .failed(let reason, _): return reason
        case .uploading(let fraction):
            return Self.progress(NSLocalizedString("sync.file.uploading", comment: "Uploading"), fraction)
        case .downloading(let fraction):
            return Self.progress(NSLocalizedString("detail.audio_downloading", comment: "Downloading"), fraction)
        }
    }

    private static func progress(_ label: String, _ fraction: Double?) -> String {
        guard let fraction, fraction.isFinite else { return label }
        return label + " " + min(1, max(0, fraction)).formatted(.percent.precision(.fractionLength(0)))
    }
}

extension LibrarySyncStatus {
    struct Content {
        let symbol: String
        let text: String
        var isBusy = false
        var isProblem = false
    }

    static func content(for phase: Phase) -> Content? {
        switch phase {
        case .off:
            return nil
        case .noAccount:
            return Content(symbol: "icloud.slash", text: NSLocalizedString("sync.status.no_account", comment: "Not signed in to iCloud"))
        case .waiting:
            return Content(symbol: "icloud", text: NSLocalizedString("sync.status.waiting", comment: "Connecting to iCloud"), isBusy: true)
        case let .files(activity, count):
            return activity.content(count: count)
        case .syncing:
            return Content(symbol: "icloud", text: NSLocalizedString("sync.status.syncing", comment: "Syncing"), isBusy: true)
        case .synced(let date):
            let ago = date.formatted(.relative(presentation: .named))
            return Content(symbol: "checkmark.icloud", text: String(format: NSLocalizedString("sync.status.synced", comment: "Synced, time ago"), ago))
        case .failed:
            return Content(symbol: "exclamationmark.icloud", text: NSLocalizedString("sync.status.failed", comment: "Sync failed"), isProblem: true)
        }
    }
}

private extension LibraryFileActivity {
    func content(count: Int) -> LibrarySyncStatus.Content {
        let text: String
        switch self {
        case .failed: text = NSLocalizedString("sync.status.file_failed", comment: "Failed files")
        case .waitingToUpload: text = NSLocalizedString("sync.status.queued", comment: "Queued uploads")
        case .uploading: text = NSLocalizedString("sync.status.uploading", comment: "Uploading files")
        case .downloading: text = NSLocalizedString("sync.status.downloading", comment: "Downloading files")
        case .waitingForWiFi: text = NSLocalizedString("sync.status.wifi", comment: "Waiting for Wi-Fi")
        case .waitingForNetwork: text = NSLocalizedString("sync.file.network", comment: "Waiting for a connection")
        case .waitingForAccount: text = NSLocalizedString("sync.file.account", comment: "Waiting for iCloud account")
        case .waitingToRetry: text = NSLocalizedString("sync.file.deferred", comment: "Scheduled retry")
        }
        return .init(symbol: self == .failed ? "exclamationmark.icloud" : "icloud",
                     text: String(format: text, count), isBusy: self == .uploading || self == .downloading,
                     isProblem: self == .failed)
    }
}
