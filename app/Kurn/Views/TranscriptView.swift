//
//  TranscriptView.swift
//  Kurn
//
//  Renders speaker-attributed transcript segments. Tapping a segment asks the
//  parent to seek the audio player to that timestamp. The active segment (while
//  the owning recording plays) is highlighted.
//

import KurnCore
import SwiftUI

struct TranscriptView: View {
    let segments: [TranscriptSegment]
    let speakers: [Speaker]
    let activeID: UUID?
    /// Seconds from the meeting start to this recording, added only to the
    /// displayed timestamp so a multi-segment transcript reads as one continuous
    /// timeline. Seeking and active-segment highlighting still use the raw,
    /// recording-relative times, since playback is per recording.
    var offset: TimeInterval = 0
    /// Recording-relative highlight markers, same convention as `startTime`.
    var highlights: [Highlight] = []
    /// Photos captured during this recording, same recording-relative
    /// timestamp convention as `highlights`.
    var photos: [MeetingPhoto] = []
    let onSeek: (TimeInterval) -> Void
    /// Presents a photo full-screen. `nil` (the default) hides the inline
    /// photo marker entirely, so call sites that don't pass `photos` don't
    /// need to pass this either.
    var onShowPhoto: ((MeetingPhoto) -> Void)?

    var body: some View {
        // Lazy: a two-hour meeting has well over a thousand segments.
        LazyVStack(alignment: .leading, spacing: 12) {
            ForEach(segments) { segment in
                TranscriptRow(
                    segment: segment, speakers: speakers, isActive: activeID == segment.id,
                    offset: offset, highlights: highlights, photos: photos,
                    onSeek: onSeek, onShowPhoto: onShowPhoto
                )
            }
        }
    }
}

/// Rows receive a Boolean, never the player's high-frequency clock.
struct TranscriptRow: View {
    let segment: TranscriptSegment
    let speakers: [Speaker]
    let isActive: Bool
    var isSearchHit = false
    var offset: TimeInterval = 0
    var highlights: [Highlight] = []
    var photos: [MeetingPhoto] = []
    let onSeek: (TimeInterval) -> Void
    var onShowPhoto: ((MeetingPhoto) -> Void)?

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private var speakerNames: [(label: String, name: String)] {
        speakers.map { ($0.label, $0.displayName) }
    }

    var body: some View {
        let speaker = speakers.first { $0.label == segment.speakerLabel }
        let name = speaker?.displayName ?? segment.speakerLabel
        let color = Color(hex: speaker?.color ?? "#888888")
        let badge = SpeakerBadge.text(for: name, label: segment.speakerLabel, among: speakerNames)
        let matchingHighlights = highlights.filter { $0.timestamp >= segment.startTime && $0.timestamp < segment.endTime }
        let matchingPhotos = photos.filter { $0.capturedAt >= segment.startTime && $0.capturedAt < segment.endTime }

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                ZStack {
                    Circle().fill(color.opacity(0.2)).frame(width: 26, height: 26)
                    // Fixed size to fit the fixed 26x26 avatar circle.
                    Text(badge)
                        .font(.system(size: 11, weight: .bold))
                        .minimumScaleFactor(0.6)
                        .lineLimit(1)
                        .foregroundStyle(color)
                        .frame(width: 24)
                }
                Text(name)
                    .font(Theme.footnoteEmphasized)
                    .foregroundStyle(color)
                Text((segment.startTime + offset).clockDisplay)
                    .font(Theme.caption2)
                    .foregroundStyle(Theme.textTertiary)
                ForEach(matchingHighlights) { highlight in
                    Button {
                        onSeek(highlight.timestamp)
                    } label: {
                        Image(systemName: "bookmark.fill")
                            .font(.caption2)
                            .foregroundStyle(Theme.highlight)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(NSLocalizedString("transcript.jump_to_highlight", comment: "Jump to highlight"))
                }
                ForEach(matchingPhotos) { photo in
                    Button {
                        onShowPhoto?(photo)
                    } label: {
                        Image(systemName: "camera.fill")
                            .font(.caption2)
                            .foregroundStyle(Theme.accent)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(NSLocalizedString("transcript.view_photo", comment: "View photo"))
                }
                Spacer()
            }
            Text(segment.text)
                .font(Theme.subheadline)
                .foregroundStyle(Theme.textPrimary.opacity(0.85))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, horizontalSizeClass == .compact ? 0 : 34)
        }
        .padding(10)
        .background(
            isActive ? AnyShapeStyle(color.opacity(0.08)) : AnyShapeStyle(.clear),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay {
            if isSearchHit {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Theme.warning, lineWidth: 2)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .overlay(alignment: .leading) {
            if isActive {
                Capsule().fill(color).frame(width: 3).padding(.vertical, 6)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { onSeek(segment.startTime) }
        .accessibilityAddTraits(.isButton)
        .accessibilityAddTraits(isSearchHit ? .isSelected : [])
        .accessibilityIdentifier("transcript.segment.\(segment.id)")
    }
}
