import Accessibility
import KurnCore
import SwiftUI

/// Flattened across recordings so the single lazy stack can scroll directly
/// to any segment and report its actual viewport visibility.
struct TranscriptDisplayRow: Identifiable {
    let recording: Recording
    let segment: TranscriptSegment
    let offset: TimeInterval
    let highlights: [Highlight]
    let photos: [MeetingPhoto]

    var id: UUID { segment.id }
}

struct TranscriptRows<Banners: View>: View {
    let rows: [TranscriptDisplayRow]
    let speakers: [Speaker]
    let navigation: TranscriptPlaybackNavigation
    let selectedHit: UUID?
    let onSeek: (Recording, TimeInterval) -> Void
    let onShowPhoto: (MeetingPhoto) -> Void
    @ViewBuilder let banners: () -> Banners

    var body: some View {
        let activeID = navigation.activeID
        LazyVStack(alignment: .leading, spacing: 12) {
            banners()
            ForEach(rows) { row in
                TranscriptRow(
                    segment: row.segment, speakers: speakers, isActive: activeID == row.id,
                    isSearchHit: selectedHit == row.id, offset: row.offset, highlights: row.highlights, photos: row.photos,
                    onSeek: { onSeek(row.recording, $0) }, onShowPhoto: onShowPhoto
                )
            }
        }
        .scrollTargetLayout()
    }
}

struct TranscriptReturnButton: View {
    let navigation: TranscriptPlaybackNavigation
    let onReturn: (UUID) -> Void

    var body: some View {
        if let id = navigation.returnTarget {
            Button { onReturn(id) } label: {
                Label(NSLocalizedString("player.back_to_current", comment: "Back to the playing line"), systemImage: "arrow.down.to.line")
                    .font(Theme.footnoteEmphasized)
            }
            .buttonStyle(.glass)
            .padding(.bottom, 8)
            .accessibilityIdentifier("transcript.back_to_current")
        }
    }
}

struct TranscriptSearchControls: View {
    let search: TranscriptSearch
    let selection: UUID?
    let onSelect: (UUID) -> Void

    var body: some View {
        HStack {
            Text(String(format: NSLocalizedString("transcript.search_count", comment: "Current search result / total"),
                        (search.index(of: selection).map { $0 + 1 } ?? 0), search.ids.count))
                .font(Theme.footnote.monospacedDigit())
                .foregroundStyle(Theme.textSecondary)
                .accessibilityLabel(search.accessibilityPosition(for: selection))
                .accessibilityIdentifier("transcript.search.count")
            Spacer()
            stepButton(-1, symbol: "chevron.up", title: NSLocalizedString("transcript.search_previous", comment: "Previous result"))
            stepButton(1, symbol: "chevron.down", title: NSLocalizedString("transcript.search_next", comment: "Next result"))
        }
    }

    private func stepButton(_ step: Int, symbol: String, title: String) -> some View {
        let target = search.target(from: selection, movingBy: step)
        return Button {
            if let target {
                onSelect(target)
                AccessibilityNotification.Announcement(search.accessibilityPosition(for: target)).post()
            }
        } label: {
            Image(systemName: symbol)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.bordered)
        .disabled(target == nil)
        .accessibilityLabel(title)
        .accessibilityIdentifier(step < 0 ? "transcript.search.previous" : "transcript.search.next")
    }
}
