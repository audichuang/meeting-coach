//
//  MeetingDetailMaterials.swift
//  Kurn
//
//  The Materials tab's first screen: counted shortcuts to each kind of
//  material, one shared section header with a labelled add button, and the
//  highlights list (which, unlike the transcript's inline markers, does not
//  need a transcript to exist).
//

import KurnCore
import SwiftUI

/// How many of each kind of material a meeting has; only non-zero kinds are shown.
struct MaterialsSummary: Equatable {
    enum MaterialKind: String, CaseIterable, Hashable {
        case highlights, photos, paperNotes, documents
    }

    var highlights = 0
    var photos = 0
    var paperNotes = 0
    var documents = 0

    func count(_ kind: MaterialKind) -> Int {
        switch kind {
        case .highlights: return highlights
        case .photos: return photos
        case .paperNotes: return paperNotes
        case .documents: return documents
        }
    }

    var entries: [(kind: MaterialKind, count: Int)] {
        MaterialKind.allCases.compactMap { kind in count(kind) > 0 ? (kind, count(kind)) : nil }
    }
}

/// Short avatar text for speakers: the first letter when it is unique among
/// the speakers shown, otherwise the first letter plus the label's trailing
/// number (or its position) so "Speaker 1" and "Speaker 2" read differently.
enum SpeakerBadge {
    static func text(for name: String, label: String, among labels: [(label: String, name: String)]) -> String {
        let initial = String(name.prefix(1)).uppercased()
        let sameInitial = labels.filter { String($0.name.prefix(1)).uppercased() == initial }
        guard sameInitial.count > 1 else { return initial }
        let digits = String(name.reversed().prefix(while: \.isNumber).reversed())
        if !digits.isEmpty { return initial + digits }
        let position = (sameInitial.firstIndex { $0.label == label } ?? 0) + 1
        return initial + String(position)
    }
}

/// A highlight with the recording it belongs to, for the Materials list.
struct MeetingHighlightItem: Identifiable {
    let id: UUID
    let recording: Recording
    let recordingIndex: Int
    /// Recording-relative, what `seek` takes.
    let timestamp: TimeInterval
    /// On the meeting's own timeline, what the row shows.
    let meetingTime: TimeInterval
}

/// A section title with an optional count and a labelled add button.
struct DetailSectionHeader: View {
    let title: String
    var count: Int?
    var actionTitle: String?
    var actionIcon = "plus"
    var isBusy = false
    var isDisabled = false
    var identifier: String?
    var action: () -> Void = {}

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Text(count.map { "\(title) \($0)" } ?? title)
                .font(Theme.subheadlineEmphasized)
                .foregroundStyle(Theme.textPrimary)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            if let actionTitle {
                Button(action: action) {
                    HStack(spacing: 4) {
                        if isBusy {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: actionIcon).accessibilityHidden(true)
                        }
                        Text(actionTitle).lineLimit(1)
                    }
                    .font(Theme.footnoteEmphasized)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Theme.tint.opacity(0.12), in: Capsule())
                    .foregroundStyle(Theme.tint)
                }
                .buttonStyle(.plain)
                .disabled(isDisabled)
                .accessibilityIdentifier(identifier ?? "")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension MeetingDetailView {
    var materialsSummary: MaterialsSummary {
        MaterialsSummary(
            highlights: sortedRecordings.reduce(0) { $0 + $1.highlights.count },
            photos: allPhotos.count,
            paperNotes: savedPaperNotes.count,
            documents: meeting.sortedAttachments.count
        )
    }

    var highlightItems: [MeetingHighlightItem] {
        sortedRecordings.enumerated().flatMap { index, recording in
            let offset = meeting.startOffset(of: recording)
            return recording.highlights.sorted { $0.timestamp < $1.timestamp }.map {
                MeetingHighlightItem(
                    id: $0.id, recording: recording, recordingIndex: index,
                    timestamp: $0.timestamp, meetingTime: $0.timestamp + offset
                )
            }
        }
    }

    private func materialsTitle(_ kind: MaterialsSummary.MaterialKind) -> String {
        switch kind {
        case .highlights: return NSLocalizedString("materials.highlights", comment: "Highlights")
        case .photos: return NSLocalizedString("detail.photos", comment: "Photos")
        case .paperNotes: return NSLocalizedString("materials.paper", comment: "Handwriting")
        case .documents: return NSLocalizedString("detail.attachments", comment: "Documents")
        }
    }

    /// One chip per kind that exists, each scrolling to its section.
    @ViewBuilder
    func materialsEntries(_ proxy: ScrollViewProxy) -> some View {
        let entries = materialsSummary.entries
        if !entries.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(entries, id: \.kind) { entry in
                        FilterChip(title: "\(materialsTitle(entry.kind)) \(entry.count)", isSelected: false) {
                            withAnimation { proxy.scrollTo(entry.kind, anchor: .top) }
                        }
                        .accessibilityIdentifier("materials.entry.\(entry.kind.rawValue)")
                    }
                }
            }
            .clearListRow(insets: EdgeInsets(top: 8, leading: 20, bottom: 4, trailing: 20))
        }
    }

    @ViewBuilder
    var highlightsSection: some View {
        let items = highlightItems
        if !items.isEmpty {
            DetailSectionHeader(title: materialsTitle(.highlights), count: items.count)
                .id(MaterialsSummary.MaterialKind.highlights)
                .clearListRow(insets: EdgeInsets(top: 16, leading: 20, bottom: 4, trailing: 20))
            ForEach(items) { item in
                Button { seek(item.recording, to: item.timestamp) } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "bookmark.fill").foregroundStyle(Theme.warning).accessibilityHidden(true)
                        Text(item.meetingTime.clockDisplay).font(Theme.subheadlineEmphasized).monospacedDigit()
                        Text(String(format: NSLocalizedString("detail.recording_n", comment: ""), item.recordingIndex + 1))
                            .font(Theme.caption).foregroundStyle(Theme.textTertiary)
                        Spacer(minLength: 8)
                        Image(systemName: "play.fill").font(Theme.caption).foregroundStyle(Theme.textSecondary)
                            .accessibilityHidden(true)
                    }
                    .padding(12)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .clearListRow(insets: EdgeInsets(top: 3, leading: 20, bottom: 3, trailing: 20))
            }
        }
    }
}
