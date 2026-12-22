//
//  NowPlayingControls.swift
//  Kurn
//
//  The control panel of `NowPlayingView`: scrub bar with highlight and photo
//  marks, transport, speed, voice enhancement and AirPlay. Its own view so the
//  player's 0.1 s tick re-renders only this panel, not the transcript.
//

import AVKit
import KurnCore
import SwiftUI

struct NowPlayingControls: View {
    let context: NowPlayingContext

    var body: some View {
        let player = context.player
        let layout = PlaybackScrubberLayout(currentTime: player.currentTime, duration: context.duration)
        let timeline = context.timeline
        VStack(spacing: 10) {
            NowPlayingScrubber(
                layout: layout,
                marks: MarkerTrack(highlights: timeline.highlightTimes, photos: timeline.photoTimes, duration: timeline.duration),
                speaker: timeline.activeIndex(at: player.currentTime).map { context.speakerName(timeline.segments[$0].speakerLabel) },
                preview: { time in timeline.lastIndex(startingAtOrBefore: time).map(context.line) },
                onSeek: { player.seek(to: $0) }
            )

            HStack(spacing: 0) {
                skipButton(-AudioPlayerService.skipInterval)
                Spacer(minLength: 0)
                Button(action: context.onTogglePlay) {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(Theme.background)
                        .contentTransition(.symbolEffect(.replace))
                        .frame(width: 72, height: 72)
                        .background(Theme.textPrimary, in: Circle())
                }
                .buttonStyle(.plain)
                .sensoryFeedback(.impact(weight: .medium), trigger: player.isPlaying)
                .accessibilityLabel(NSLocalizedString(
                    player.isPlaying ? "detail.pause_recording" : "detail.play_recording",
                    comment: "Play or pause the recording"
                ))
                .accessibilityIdentifier("player.play")
                Spacer(minLength: 0)
                skipButton(AudioPlayerService.skipInterval)
            }
            .frame(maxWidth: 300)

            HStack(spacing: 8) {
                rateMenu(player)
                Spacer(minLength: 0)
                EnhancementToggle(context: context)
                Spacer(minLength: 0)
                AudioRoutePicker()
                    .frame(width: 44, height: 44)
                    .accessibilityLabel(NSLocalizedString("player.airplay", comment: "Choose audio output"))
            }
            Text(NSLocalizedString("player.enhancement.footnote", comment: "Voice enhancement is remembered"))
                .font(Theme.caption2)
                .foregroundStyle(Theme.textTertiary)
                .multilineTextAlignment(.center)
        }
    }

    private func skipButton(_ interval: TimeInterval) -> some View {
        Button { context.player.skip(by: interval) } label: {
            Image(systemName: interval < 0 ? "gobackward.15" : "goforward.15")
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(Theme.textPrimary)
                .frame(width: 60, height: 60)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(NSLocalizedString(
            interval < 0 ? "detail.skip_backward" : "detail.skip_forward",
            comment: "Skip 15 seconds"
        ))
    }

    private func rateMenu(_ player: AudioPlayerService) -> some View {
        Menu {
            Picker(
                NSLocalizedString("detail.playback_speed", comment: "Playback speed"),
                selection: Binding(get: { player.playbackRate }, set: { player.setRate($0) })
            ) {
                ForEach(AudioPlayerService.rateOptions.sorted(), id: \.self) { rate in
                    Text(PlaybackScrubberLayout.rateLabel(rate)).tag(rate)
                }
            }
        } label: {
            Text(PlaybackScrubberLayout.rateLabel(player.playbackRate))
                .font(Theme.subheadlineEmphasized.monospacedDigit())
                .foregroundStyle(player.playbackRate == 1 ? Theme.textPrimary : Theme.accent)
                .frame(minWidth: 44, minHeight: 36)
                .padding(.horizontal, 6)
                .background(Theme.fill, in: Capsule())
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .sensoryFeedback(.selection, trigger: player.playbackRate)
        .accessibilityLabel(NSLocalizedString("detail.playback_speed", comment: "Playback speed"))
        .accessibilityValue(PlaybackScrubberLayout.rateLabel(player.playbackRate))
    }
}

/// The Music-app scrub bar: thick, with a thumb, growing while held. Seeks once
/// on release so a drag doesn't queue dozens of seeks; while dragging, a bubble
/// shows the time and the transcript line under the finger.
private struct NowPlayingScrubber: View {
    let layout: PlaybackScrubberLayout
    let marks: MarkerTrack
    /// Who is speaking now, between the two times.
    let speaker: String?
    let preview: (TimeInterval) -> String?
    let onSeek: (TimeInterval) -> Void

    @State private var dragFraction: Double?

    private var isDragging: Bool { dragFraction != nil }
    private var fraction: Double { dragFraction ?? layout.fraction }
    private var shownTime: TimeInterval { fraction * layout.sliderUpperBound }

    var body: some View {
        VStack(spacing: 4) {
            marks.frame(height: 8)
            GeometryReader { proxy in
                let width = proxy.size.width
                let barHeight: CGFloat = isDragging ? 16 : 8
                let thumb: CGFloat = isDragging ? 26 : 16
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.fill).frame(height: barHeight)
                    Capsule().fill(Theme.textPrimary).frame(width: max(width * fraction, barHeight), height: barHeight)
                    Circle()
                        .fill(Theme.textPrimary)
                        .shadow(color: .black.opacity(0.25), radius: 3, y: 1)
                        .frame(width: thumb, height: thumb)
                        .offset(x: min(max(width * fraction - thumb / 2, 0), max(width - thumb, 0)))
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard layout.playableDuration > 0, width > 0 else { return }
                            dragFraction = min(max(value.location.x / width, 0), 1)
                        }
                        .onEnded { _ in
                            if let dragFraction { onSeek(dragFraction * layout.sliderUpperBound) }
                            dragFraction = nil
                        }
                )
                .overlay(alignment: .top) {
                    // A zero-height anchor at the bar's top edge, so the bubble sits above it.
                    Color.clear.frame(height: 0).overlay(alignment: .bottom) {
                        if isDragging { bubble(width: width).padding(.bottom, 2) }
                    }
                }
            }
            .frame(height: 44)
            .animation(.spring(duration: 0.25), value: isDragging)
            .sensoryFeedback(.impact(weight: .light), trigger: isDragging)

            HStack {
                Text(shownTime.clockDisplay)
                Spacer(minLength: 8)
                if let speaker, !isDragging {
                    Text(speaker).lineLimit(1).foregroundStyle(Theme.textSecondary)
                    Spacer(minLength: 8)
                }
                Text(PlaybackTimeline.remainingDisplay(currentTime: shownTime, duration: layout.playableDuration))
            }
            .font(Theme.caption.monospacedDigit())
            .foregroundStyle(isDragging ? Theme.textPrimary : Theme.textSecondary)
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
        .accessibilityIdentifier("player.scrubber")
    }

    private func bubble(width: CGFloat) -> some View {
        let bubbleWidth = min(width, 280)
        let centre = min(max(width * fraction, bubbleWidth / 2), width - bubbleWidth / 2)
        return VStack(alignment: .leading, spacing: 2) {
            Text(shownTime.clockDisplay).font(Theme.captionEmphasized.monospacedDigit())
            if let line = preview(shownTime) {
                Text(line).font(Theme.caption).lineLimit(2)
            }
        }
        .foregroundStyle(Theme.textPrimary)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(width: bubbleWidth, alignment: .leading)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .shadow(color: .black.opacity(0.2), radius: 6, y: 2)
        .fixedSize(horizontal: false, vertical: true)
        .offset(x: centre - width / 2)
        .allowsHitTesting(false)
    }
}

/// Highlight (amber triangle) and photo (dot) marks above the scrub bar,
/// bucketed to the drawn width. Equatable inputs and no player reads, so it
/// redraws when the marks or the width change, not on every tick.
private struct MarkerTrack: View, Equatable {
    let highlights: [TimeInterval]
    let photos: [TimeInterval]
    let duration: TimeInterval

    var body: some View {
        Canvas { context, size in
            let timeline = PlaybackTimeline(segments: [], highlightTimes: highlights, photoTimes: photos, duration: duration)
            for marker in timeline.markers(buckets: max(Int(size.width / 8), 1)) {
                let x = size.width * marker.fraction
                switch marker.kind {
                case .highlight:
                    var path = Path()
                    path.move(to: CGPoint(x: x - 4, y: 0))
                    path.addLine(to: CGPoint(x: x + 4, y: 0))
                    path.addLine(to: CGPoint(x: x, y: size.height))
                    path.closeSubpath()
                    context.fill(path, with: .color(Theme.highlight))
                case .photo:
                    let dot = CGRect(x: x - 2.5, y: size.height / 2 - 2.5, width: 5, height: 5)
                    context.fill(Path(ellipseIn: dot), with: .color(Theme.textSecondary))
                }
            }
        }
        .accessibilityHidden(true)
    }
}

/// The labelled voice-enhancement switch: 原聲 / 處理中 x% / 增強 / 失敗.
private struct EnhancementToggle: View {
    let context: NowPlayingContext

    // Observe progress at the button so a render tick does not rebuild the
    // scrubber, marker track or audio-route control.
    private var isEnhanced: Bool { context.player.isPlayingEnhanced }
    private var progress: Double? { context.enhancement.progress(for: context.recording) }
    private var hasFailed: Bool { context.enhancement.hasFailed(context.recording) }

    private var state: String {
        if let progress {
            return String(
                format: NSLocalizedString("player.enhancement.processing", comment: "Enhancing, with percent"),
                Int((min(max(progress, 0), 1) * 100).rounded())
            )
        }
        if isEnhanced { return NSLocalizedString("player.enhancement.on", comment: "Playing the enhanced audio") }
        if hasFailed { return NSLocalizedString("player.enhancement.failed", comment: "Enhancement failed") }
        return NSLocalizedString("player.enhancement.original", comment: "Playing the original audio")
    }

    var body: some View {
        Button(action: context.onToggleEnhancement) {
            HStack(spacing: 8) {
                ZStack {
                    if let progress {
                        Circle().stroke(Theme.fill, lineWidth: 2.5)
                        Circle()
                            .trim(from: 0, to: min(max(progress, 0), 1))
                            .stroke(Theme.accent, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                    }
                    Image(systemName: hasFailed && !isEnhanced && progress == nil ? "exclamationmark.triangle.fill" : "waveform")
                        .font(.system(size: progress == nil ? 15 : 10, weight: .semibold))
                        .accessibilityHidden(true)
                }
                .frame(width: 24, height: 24)
                VStack(alignment: .leading, spacing: 0) {
                    Text(NSLocalizedString("player.enhancement", comment: "Voice enhancement"))
                        .font(Theme.captionEmphasized)
                    Text(state).font(Theme.caption2).monospacedDigit()
                }
                .lineLimit(1)
            }
            .foregroundStyle(isEnhanced ? Color.white : (hasFailed && progress == nil ? Theme.warning : Theme.textPrimary))
            .padding(.leading, 10)
            .padding(.trailing, 14)
            .frame(minHeight: 44)
            .background(isEnhanced ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(Theme.fill), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(progress != nil)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(NSLocalizedString("player.enhancement", comment: "Voice enhancement"))
        .accessibilityValue(state)
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("player.enhancement")
    }
}

/// The system AirPlay / Bluetooth output picker.
private struct AudioRoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.prioritizesVideoDevices = false
        view.tintColor = .label
        view.activeTintColor = .systemBlue
        return view
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}
