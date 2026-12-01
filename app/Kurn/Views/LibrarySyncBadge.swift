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
        if let content = LibrarySyncStatus.content(for: status.phase) {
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
}
