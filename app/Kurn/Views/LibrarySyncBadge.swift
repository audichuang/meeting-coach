//
//  LibrarySyncBadge.swift
//  Kurn
//
//  One quiet line saying whether iCloud sync is current, beside the list's
//  date chips and on the sync settings screen. Hidden while sync is off.
//

import SwiftUI

struct LibrarySyncBadge: View {
    let status: LibrarySyncStatus

    var body: some View {
        if let content {
            HStack(spacing: 4) {
                if content.isBusy {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: content.symbol)
                        .accessibilityHidden(true)
                }
                Text(content.text)
                    .lineLimit(1)
            }
            .font(Theme.caption)
            .foregroundStyle(content.isProblem ? Theme.warning : Theme.textTertiary)
            .accessibilityElement(children: .combine)
        }
    }

    private struct Content {
        let symbol: String
        let text: String
        var isBusy = false
        var isProblem = false
    }

    private var content: Content? {
        switch status.phase {
        case .off:
            return nil
        case .noAccount:
            return Content(symbol: "icloud.slash", text: NSLocalizedString("sync.status.no_account", comment: "Not signed in to iCloud"), isProblem: true)
        case .waiting:
            return Content(symbol: "icloud", text: NSLocalizedString("sync.status.waiting", comment: "Connecting to iCloud"), isBusy: true)
        case .syncing(let downloads) where downloads > 0:
            return Content(
                symbol: "icloud.and.arrow.down",
                text: String(format: NSLocalizedString("sync.status.downloading", comment: "Downloading N files"), downloads),
                isBusy: true
            )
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
