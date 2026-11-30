//
//  MiniPlayerBar.swift
//  Kurn
//
//  The meeting's one mini player: a glass capsule pinned to the bottom of every
//  section of the meeting detail (and the handwritten-notes sheet) while a
//  recording is loaded. Tapping or swiping it up opens `NowPlayingView`.
//

import KurnCore
import SwiftUI

/// Everything the mini player and the Now Playing sheet need about the loaded
/// recording. Built by the meeting detail, which owns the one
/// `AudioPlayerService`, so both surfaces drive the same player.
@MainActor
struct NowPlayingContext {
    let player: AudioPlayerService
    let enhancement: PlaybackEnhancementViewModel
    let meetingTitle: String
    let recording: Recording
    /// "Recording 2".
    let recordingTitle: String
    /// Seconds from the meeting start, for the transcript's displayed times.
    let offset: TimeInterval
    let timeline: PlaybackTimeline
    let speakers: [Speaker]
    let onTogglePlay: () -> Void
    let onToggleEnhancement: () -> Void
    /// Seeks within this recording and plays (a tapped transcript line).
    let onPlayFrom: (TimeInterval) -> Void

    /// Reads the player, so only call it from a view that may tick.
    var duration: TimeInterval { player.duration > 0 ? player.duration : recording.duration }

    func speakerName(_ label: String) -> String {
        speakers.first { $0.label == label }?.displayName ?? label
    }

    /// "Speaker 2: what they said", for one-line previews.
    func line(at index: Int) -> String {
        let segment = timeline.segments[index]
        return speakerName(segment.speakerLabel) + "：" + segment.text
    }
}

/// Zoom-transition identity shared by the mini bar (source) and the Now Playing sheet.
enum PlayerZoom {
    static let sourceID = "miniPlayer"
}

/// Says the enhancement switch failed and the original audio is still playing.
struct EnhancementSwapNotice: View {
    let context: NowPlayingContext

    var body: some View {
        if context.enhancement.hasSwapFailed(context.recording) {
            MiniPlayerNotice(
                isLoading: false,
                message: NSLocalizedString("player.enhancement.swap_failed", comment: "Switching voice enhancement failed; still playing the previous audio"),
                onDismiss: { context.enhancement.setSwapFailed(false, for: context.recording) }
            )
        }
    }
}

struct MiniPlayerBar: View {
    let context: NowPlayingContext
    let onExpand: () -> Void
    var playButtonID = "player.mini.play"
    /// Lets the Now Playing sheet zoom out of this bar; nil skips the transition.
    var zoomNamespace: Namespace.ID?

    var body: some View {
        VStack(spacing: 0) {
            EnhancementSwapNotice(context: context)
            bar
        }
    }

    @ViewBuilder
    private var bar: some View {
        let player = context.player
        let time = player.currentTime
        let duration = context.duration
        let layout = PlaybackScrubberLayout(currentTime: time, duration: duration)
        HStack(spacing: 0) {
            Button(action: onExpand) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(context.timeline.activeIndex(at: time).map(context.line) ?? context.recordingTitle)
                        .font(Theme.subheadlineEmphasized)
                        .foregroundStyle(Theme.textPrimary)
                    Text("\(context.recordingTitle) · \(layout.boundedCurrentTime.clockDisplay) / "
                        + PlaybackTimeline.remainingDisplay(currentTime: time, duration: duration))
                        .font(Theme.caption.monospacedDigit())
                        .foregroundStyle(Theme.textSecondary)
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityHint(NSLocalizedString("player.open_hint", comment: "Opens the Now Playing screen"))
            .accessibilityIdentifier("player.mini.expand")

            MiniPlayerSkipButton(interval: -AudioPlayerService.skipInterval) { player.skip(by: $0) }
            Button(action: context.onTogglePlay) {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(NSLocalizedString(
                player.isPlaying ? "detail.pause_recording" : "detail.play_recording",
                comment: "Play or pause the recording"
            ))
            .accessibilityIdentifier(playButtonID)
            MiniPlayerSkipButton(interval: AudioPlayerService.skipInterval) { player.skip(by: $0) }
        }
        .padding(.leading, 20)
        .padding(.trailing, 8)
        .frame(minHeight: 56)
        .overlay(alignment: .bottom) {
            GeometryReader { proxy in
                Capsule()
                    .fill(Theme.fill)
                    .overlay(alignment: .leading) {
                        Capsule().fill(Theme.textSecondary).frame(width: proxy.size.width * layout.fraction)
                    }
            }
            .frame(height: 2)
            .padding(.horizontal, 22)
            .padding(.bottom, 3)
            .accessibilityHidden(true)
        }
        .glassEffect(.regular.interactive(), in: .capsule)
        .modifier(ZoomSource(namespace: zoomNamespace))
        .simultaneousGesture(
            DragGesture(minimumDistance: 16).onEnded { value in
                if value.translation.height < -24 { onExpand() }
            }
        )
        .miniPlayerPlacement()
    }
}

/// The capsule while there is nothing to play yet: the audio is coming down
/// from iCloud, or loading it failed.
struct MiniPlayerNotice: View {
    let isLoading: Bool
    let message: String
    var onRetry: (() -> Void)?
    var onDismiss: (() -> Void)?

    var body: some View {
        HStack(spacing: 10) {
            if isLoading {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(Theme.warning)
                    .accessibilityHidden(true)
            }
            Text(message)
                .font(Theme.footnote)
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let onRetry {
                Button(NSLocalizedString("player.retry", comment: "Retry"), action: onRetry)
                    .font(Theme.footnoteEmphasized)
                    .buttonStyle(.borderless)
            }
            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(Theme.footnoteEmphasized)
                        .foregroundStyle(Theme.textSecondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(NSLocalizedString("player.dismiss", comment: "Dismiss"))
            }
        }
        .padding(.leading, 20)
        .padding(.trailing, onDismiss == nil ? 20 : 6)
        .frame(minHeight: 56)
        .glassEffect(.regular, in: .capsule)
        .accessibilityIdentifier("player.mini.notice")
        .miniPlayerPlacement()
    }
}

private struct ZoomSource: ViewModifier {
    let namespace: Namespace.ID?

    func body(content: Content) -> some View {
        if let namespace {
            content.matchedTransitionSource(id: PlayerZoom.sourceID, in: namespace)
        } else {
            content
        }
    }
}

private struct MiniPlayerSkipButton: View {
    let interval: TimeInterval
    let onSkip: (TimeInterval) -> Void

    var body: some View {
        Button { onSkip(interval) } label: {
            Image(systemName: interval < 0 ? "gobackward.15" : "goforward.15")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(Theme.textPrimary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(NSLocalizedString(
            interval < 0 ? "detail.skip_backward" : "detail.skip_forward",
            comment: "Skip 15 seconds"
        ))
    }
}

private extension View {
    /// Centred, never wider than a comfortable reach on iPad, and a 12 pt
    /// margin on a phone.
    func miniPlayerPlacement() -> some View {
        frame(maxWidth: 560)
            .padding(.horizontal, 12)
            .padding(.bottom, 6)
            .frame(maxWidth: .infinity)
    }
}
