//
//  NowPlayingView.swift
//  Kurn
//
//  The "Now Playing" sheet the mini player opens: the transcript following
//  playback like lyrics, and the full transport. Presented as a sheet over the
//  meeting detail rather than pushed, so opening or closing it never tears
//  down the detail's player.
//

import KurnCore
import SwiftUI

struct NowPlayingView: View {
    let context: NowPlayingContext
    var zoomNamespace: Namespace.ID?

    @Environment(\.dismiss) private var dismiss
    /// The playing segment's index. Updated by `ActiveSegmentTracker` only when
    /// the line changes, so this view never re-renders on the 0.1 s tick.
    @State private var activeIndex: Int?
    /// Off once the user scrolls the transcript themselves.
    @State private var isFollowing = true
    @State private var detent: PresentationDetent = .large

    var body: some View {
        GeometryReader { proxy in
            if proxy.size.width > proxy.size.height, proxy.size.width >= 640 {
                HStack(spacing: 0) {
                    transcript.frame(width: proxy.size.width * 0.58)
                    VStack(spacing: 0) {
                        header
                        Spacer(minLength: 16)
                        NowPlayingControls(context: context)
                    }
                    .padding(24)
                }
            } else {
                VStack(spacing: 0) {
                    header.padding(.horizontal, 20).padding(.top, 20).padding(.bottom, 8)
                    transcript
                    NowPlayingControls(context: context)
                        .padding(.horizontal, 24)
                        .padding(.top, 12)
                        .padding(.bottom, 8)
                }
            }
        }
        .background(ActiveSegmentTracker(player: context.player, timeline: context.timeline, activeIndex: $activeIndex))
        // iPad: a page-sized sheet (detents only apply in compact width).
        .presentationSizing(.page)
        .presentationDetents([.medium, .large], selection: $detent)
        .presentationDragIndicator(.visible)
        .modifier(ZoomDestination(namespace: zoomNamespace))
    }

    private var header: some View {
        VStack(spacing: 8) {
            EnhancementSwapNotice(context: context)
            titleRow
        }
    }

    private var titleRow: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(context.meetingTitle)
                    .font(Theme.title3)
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(2)
                Text(context.recordingTitle + " · " + context.recording.recordedAt.compactDisplay)
                    .font(Theme.footnote)
                    .foregroundStyle(Theme.textSecondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button { dismiss() } label: {
                Image(systemName: "chevron.down")
                    .font(Theme.bodyEmphasized)
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .accessibilityLabel(NSLocalizedString("player.close", comment: "Close Now Playing"))
            .accessibilityIdentifier("player.close")
        }
    }

    @ViewBuilder
    private var transcript: some View {
        let segments = context.timeline.segments
        if segments.isEmpty {
            ContentUnavailableView(
                NSLocalizedString("player.no_transcript", comment: "This recording has no transcript yet"),
                systemImage: "text.alignleft"
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            // A constant per active line, so rows re-render only when it changes.
            let activeStart = activeIndex.map { segments[$0].startTime }
            ScrollViewReader { proxy in
                ScrollView {
                    TranscriptView(
                        segments: segments,
                        speakers: context.speakers,
                        activeTime: { activeStart },
                        offset: context.offset,
                        highlights: context.recording.highlights,
                        onSeek: { time in
                            isFollowing = true
                            context.onPlayFrom(time)
                        }
                    )
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                }
                // Lines fade into the edges like Music's lyrics instead of being cut.
                .mask(LinearGradient(
                    stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.05),
                            .init(color: .black, location: 0.95), .init(color: .clear, location: 1)],
                    startPoint: .top,
                    endPoint: .bottom
                ))
                .onScrollPhaseChange { _, phase in
                    if phase == .interacting { isFollowing = false }
                }
                .onAppear { scroll(proxy, animated: false) }
                .onChange(of: activeIndex) { _, _ in
                    if isFollowing { scroll(proxy, animated: true) }
                }
                .overlay(alignment: .bottom) {
                    if !isFollowing, activeIndex != nil {
                        Button {
                            isFollowing = true
                            scroll(proxy, animated: true)
                        } label: {
                            Label(NSLocalizedString("player.back_to_current", comment: "Back to the playing line"), systemImage: "arrow.down.to.line")
                                .font(Theme.footnoteEmphasized)
                        }
                        .buttonStyle(.glass)
                        .padding(.bottom, 8)
                        .accessibilityIdentifier("player.back_to_current")
                    }
                }
            }
        }
    }

    private func scroll(_ proxy: ScrollViewProxy, animated: Bool) {
        guard let activeIndex else { return }
        let id = context.timeline.segments[activeIndex].id
        let anchor = UnitPoint(x: 0.5, y: 0.3)
        if animated {
            withAnimation(.easeInOut(duration: 0.35)) { proxy.scrollTo(id, anchor: anchor) }
        } else {
            proxy.scrollTo(id, anchor: anchor)
        }
    }
}

private struct ZoomDestination: ViewModifier {
    let namespace: Namespace.ID?

    func body(content: Content) -> some View {
        if let namespace {
            content.navigationTransition(.zoom(sourceID: PlayerZoom.sourceID, in: namespace))
        } else {
            content
        }
    }
}

/// Reads the player's 0.1 s tick in its own body and publishes only a change
/// of playing line.
private struct ActiveSegmentTracker: View {
    let player: AudioPlayerService
    let timeline: PlaybackTimeline
    @Binding var activeIndex: Int?

    var body: some View {
        let index = timeline.activeIndex(at: player.currentTime)
        Color.clear.onChange(of: index, initial: true) { _, new in activeIndex = new }
    }
}
