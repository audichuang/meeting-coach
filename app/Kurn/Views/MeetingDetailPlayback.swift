//
//  MeetingDetailPlayback.swift
//  Kurn
//
//  The meeting detail's one player surface: the mini player shown on every
//  section and the Now Playing sheet it opens, both driven by the detail's
//  own `AudioPlayerService`.
//

import KurnCore
import SwiftUI

extension MeetingDetailView {
    /// Nil until a recording is loaded. Reads only `loadedFileName` from the
    /// player, so the detail doesn't re-render on the playback tick.
    var nowPlayingContext: NowPlayingContext? {
        guard let index = sortedRecordings.firstIndex(where: { $0.fileName == playback.player.loadedFileName }) else { return nil }
        let recording = sortedRecordings[index]
        return NowPlayingContext(
            player: playback.player,
            enhancement: playback.enhancement,
            meetingTitle: meeting.title,
            recording: recording,
            recordingTitle: String(format: NSLocalizedString("detail.recording_n", comment: ""), index + 1),
            offset: startOffset(of: recording),
            timeline: PlaybackTimeline(
                segments: recording.transcript?.segments ?? [],
                highlightTimes: recording.highlights.map(\.timestamp).sorted(),
                photoTimes: recording.photos.map(\.capturedAt).sorted(),
                duration: recording.duration
            ),
            speakers: meeting.speakers,
            onTogglePlay: { playback.toggle(recording) },
            onToggleEnhancement: { playback.toggleEnhancement(recording) },
            onPlayFrom: { playback.seek(recording, to: $0) }
        )
    }

    /// Hidden while a recording session runs: its own mini bar takes the
    /// bottom edge and playback is blocked anyway.
    @ViewBuilder
    var miniPlayer: some View {
        if !recordingSession.isActive {
            if let context = nowPlayingContext {
                MiniPlayerBar(context: context, onExpand: { showingNowPlaying = true }, zoomNamespace: playerZoom)
            } else if playback.fetchingAudioFor != nil {
                MiniPlayerNotice(
                    isLoading: true,
                    message: NSLocalizedString("detail.audio_downloading", comment: "Downloading the recording from iCloud")
                )
            } else if let failure = playback.failure,
                      let recording = sortedRecordings.first(where: { $0.id == failure.recordingID }) {
                MiniPlayerNotice(
                    isLoading: false,
                    message: failure.message,
                    onRetry: { playback.toggle(recording) },
                    onDismiss: { playback.failure = nil }
                )
            }
        }
    }

    @ViewBuilder
    var nowPlayingSheet: some View {
        if let context = nowPlayingContext {
            NowPlayingView(context: context, zoomNamespace: playerZoom)
        } else {
            // The recording was unloaded (deleted, or the detail stopped it).
            Color.clear.onAppear { showingNowPlaying = false }
        }
    }
}
