import SwiftUI

/// Now Playing–style controls: a scrub bar that thickens while dragged, elapsed
/// and remaining time under it, then plain transport glyphs on the host's glass.
struct SegmentPlaybackScrubber: View {
    let currentTime: TimeInterval
    let duration: TimeInterval
    let isPlaying: Bool
    let playbackRate: Float
    let isEnhanced: Bool
    let enhancementProgress: Double?
    let onSeek: (TimeInterval) -> Void
    let onSkip: (TimeInterval) -> Void
    let onSetRate: (Float) -> Void
    let onToggleEnhancement: () -> Void
    /// Adds a centre play/pause button, for hosts (the Transcript tab's bar)
    /// that have no row button of their own.
    var onTogglePlay: (() -> Void)?
    /// Aligns the scrubber under the recording row's play button; 0 when standalone.
    var leadingInset: CGFloat = 46

    private static let tapSize: CGFloat = 44

    private var layout: PlaybackScrubberLayout {
        PlaybackScrubberLayout(currentTime: currentTime, duration: duration)
    }

    private var isEnhancing: Bool { enhancementProgress != nil }

    var body: some View {
        VStack(spacing: 4) {
            PlaybackScrubBar(layout: layout, onSeek: onSeek)

            HStack(spacing: 0) {
                rateMenu
                Spacer(minLength: 0)
                skipButton(by: -AudioPlayerService.skipInterval)
                Spacer(minLength: 0)
                if let onTogglePlay {
                    playButton(onTogglePlay)
                    Spacer(minLength: 0)
                }
                skipButton(by: AudioPlayerService.skipInterval)
                Spacer(minLength: 0)
                enhancementButton
            }
            // Keeps the glyphs grouped on a wide iPad bar instead of flung to the edges.
            .frame(maxWidth: 420)

            if let enhancementProgress {
                EnhancementProgressView(progress: enhancementProgress)
            }
        }
        .padding(.leading, leadingInset)
        // `.contain` rather than `.combine`: combining flattens the children into
        // one element, which makes the speed and enhancement buttons unreachable
        // to VoiceOver.
        .accessibilityElement(children: .contain)
    }

    private var rateMenu: some View {
        Menu {
            Picker(
                NSLocalizedString("detail.playback_speed", comment: "Playback speed"),
                selection: Binding(get: { playbackRate }, set: onSetRate)
            ) {
                ForEach(AudioPlayerService.rateOptions.sorted(), id: \.self) { rate in
                    Text(PlaybackScrubberLayout.rateLabel(rate)).tag(rate)
                }
            }
        } label: {
            Text(PlaybackScrubberLayout.rateLabel(playbackRate))
                .font(Theme.subheadlineEmphasized.monospacedDigit())
                .foregroundStyle(playbackRate == 1 ? Theme.textSecondary : Theme.accent)
                .frame(width: Self.tapSize, height: Self.tapSize)
                .contentShape(Rectangle())
        }
        .sensoryFeedback(.selection, trigger: playbackRate)
        .accessibilityLabel(NSLocalizedString("detail.playback_speed", comment: "Playback speed"))
        .accessibilityValue(PlaybackScrubberLayout.rateLabel(playbackRate))
    }

    private func skipButton(by interval: TimeInterval) -> some View {
        Button { onSkip(interval) } label: {
            Image(systemName: interval < 0 ? "gobackward.15" : "goforward.15")
                .font(.system(size: 24, weight: .medium))
                .foregroundStyle(Theme.textPrimary)
                .frame(width: 52, height: 52)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(NSLocalizedString(
            interval < 0 ? "detail.skip_backward" : "detail.skip_forward",
            comment: "Skip 15 seconds"
        ))
    }

    private func playButton(_ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                .font(.system(size: 34, weight: .semibold))
                .foregroundStyle(Theme.textPrimary)
                // `.replace` rather than `.replace.byLayer`: the by-layer variant
                // has crashed swapping between `.fill` symbols on 26.x.
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 64, height: 64)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.impact(weight: .medium), trigger: isPlaying)
        .accessibilityLabel(NSLocalizedString(
            isPlaying ? "detail.pause_recording" : "detail.play_recording",
            comment: "Play or pause the recording"
        ))
    }

    private var enhancementButton: some View {
        Button(action: onToggleEnhancement) {
            Group {
                if isEnhancing {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "sparkles")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(isEnhanced ? Theme.accent : Theme.textSecondary)
                        .symbolEffect(.bounce, value: isEnhanced)
                }
            }
            .frame(width: Self.tapSize, height: Self.tapSize)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isEnhancing)
        .accessibilityLabel(NSLocalizedString("detail.playback_enhancement", comment: "Enhanced audio"))
        .accessibilityValue(
            isEnhancing
                ? NSLocalizedString("detail.enhancing_audio", comment: "Enhancing audio")
                : (isEnhanced
                    ? NSLocalizedString("common.on", comment: "On")
                    : NSLocalizedString("common.off", comment: "Off"))
        )
    }
}

/// The Music-app scrub bar: a thin capsule anywhere along which a drag seeks,
/// growing while held. Seeks once on release so a drag doesn't queue dozens of
/// seeks; the time labels follow the finger meanwhile.
private struct PlaybackScrubBar: View {
    let layout: PlaybackScrubberLayout
    let onSeek: (TimeInterval) -> Void

    @State private var dragFraction: Double?

    private var isDragging: Bool { dragFraction != nil }
    private var fraction: Double { dragFraction ?? layout.fraction }
    private var shownTime: TimeInterval { fraction * layout.sliderUpperBound }
    private var isEnabled: Bool { layout.playableDuration > 0 }

    var body: some View {
        VStack(spacing: 2) {
            GeometryReader { proxy in
                let width = proxy.size.width
                Capsule()
                    .fill(Theme.fill)
                    .overlay(alignment: .leading) {
                        Rectangle()
                            .fill(isDragging ? Theme.textPrimary : Theme.textSecondary)
                            .frame(width: width * fraction)
                    }
                    .clipShape(Capsule())
                    .frame(height: isDragging ? 12 : 6)
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                guard isEnabled, width > 0 else { return }
                                dragFraction = min(max(value.location.x / width, 0), 1)
                            }
                            .onEnded { _ in
                                if let dragFraction { onSeek(dragFraction * layout.sliderUpperBound) }
                                dragFraction = nil
                            }
                    )
            }
            .frame(height: 28)
            .animation(.spring(duration: 0.3), value: isDragging)
            .sensoryFeedback(.impact(weight: .light), trigger: isDragging)

            HStack {
                Text(shownTime.clockDisplay)
                Spacer(minLength: 8)
                Text("-" + max(layout.playableDuration - shownTime, 0).clockDisplay)
            }
            .font(Theme.caption2Emphasized.monospacedDigit())
            .foregroundStyle(isDragging ? Theme.textPrimary : Theme.textTertiary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(NSLocalizedString("detail.playback_position", comment: "Playback position"))
        .accessibilityValue("\(layout.boundedCurrentTime.clockDisplay) / \(layout.playableDuration.clockDisplay)")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: onSeek(layout.boundedCurrentTime + AudioPlayerService.skipInterval)
            case .decrement: onSeek(max(layout.boundedCurrentTime - AudioPlayerService.skipInterval, 0))
            @unknown default: break
            }
        }
    }
}
