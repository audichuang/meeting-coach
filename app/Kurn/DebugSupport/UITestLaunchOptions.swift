//
//  UITestLaunchOptions.swift
//  Kurn
//
//  Launch arguments only the UI test flows pass. `#if DEBUG` only, compiled
//  out of Release, like the "UI-Testing-Screenshots" seam in `KurnApp`.
//

#if DEBUG
import UIKit
import SwiftData

enum UITestLaunchOptions {
    @MainActor
    static func fileSyncPreview(
        context: ModelContext,
        arguments: [String] = ProcessInfo.processInfo.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> LibrarySyncStatus? {
        guard arguments.contains("UI-Testing-Screenshots"),
              let mode = environment["KURN_DEBUG_FILE_SYNC"] else { return nil }
        let state: LibraryFileState
        switch mode {
        case "queued": state = .waitingToUpload
        case "upload": state = .uploading(0.42)
        case "upload-start": state = .uploading(nil)
        case "download": state = .downloading(0.42)
        case "download-start": state = .downloading(nil)
        case "missing": state = .notOnThisDevice
        case "network": state = .waitingForNetwork
        case "account": state = .waitingForAccount
        case "retry-later": state = .waitingToRetry
        case "wifi": state = .waitingForWiFi
        case "quota": state = .failed(reason: NSLocalizedString("sync.file.quota", comment: ""), retryable: false)
        case "space": state = .failed(reason: NSLocalizedString("error.resource_disk_full", comment: ""), retryable: true)
        case "backed-up": state = .backedUp
        default: return nil
        }
        let status = LibrarySyncStatus(isEnabled: true, fileSync: nil)
        for recording in (try? context.fetch(FetchDescriptor<Recording>())) ?? [] {
            status.screenshotStates[recording.fileName] = state
        }
        status.record(id: UUID(), isImport: false, endedAt: Date(), succeeded: true)
        return status
    }

    /// Turns off UIKit animations — sheet presentation, navigation pushes,
    /// swipe-action reveals. A tap that lands while one of them is still
    /// running is silently dropped, which is the commonest source of a flow
    /// failing later on an unrelated "element missing"; without them each
    /// transition also stops costing its animation time.
    static let disableAnimations = "UI-Testing-DisableAnimations"

    @MainActor
    static func apply(arguments: [String] = ProcessInfo.processInfo.arguments) {
        if arguments.contains(disableAnimations) {
            UIView.setAnimationsEnabled(false)
        }
    }
}
#endif
