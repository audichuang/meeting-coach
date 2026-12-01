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

/// A recording whose audio could not be loaded or played, kept for the mini player's
/// retry instead of a one-off alert.
struct PlaybackFailure: Equatable {
    let recordingID: UUID
    let message: String
}

extension MeetingDetailView {
    /// Nil until a recording is loaded. Reads only `loadedFileName` from the
    /// player, so the detail doesn't re-render on the playback tick.
    var nowPlayingContext: NowPlayingContext? {
        guard let index = sortedRecordings.firstIndex(where: { $0.fileName == player.loadedFileName }) else { return nil }
        let recording = sortedRecordings[index]
        return NowPlayingContext(
            player: player,
            enhancement: enhancement,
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
            onTogglePlay: { togglePlay(recording) },
            onToggleEnhancement: { toggleEnhancement(recording) },
            onPlayFrom: { seek(recording, to: $0) }
        )
    }

    /// Hidden while a recording session runs: its own mini bar takes the
    /// bottom edge and playback is blocked anyway.
    @ViewBuilder
    var miniPlayer: some View {
        if !recordingSession.isActive {
            if let context = nowPlayingContext {
                MiniPlayerBar(context: context, onExpand: { showingNowPlaying = true }, zoomNamespace: playerZoom)
            } else if fetchingAudioFor != nil {
                MiniPlayerNotice(
                    isLoading: true,
                    message: NSLocalizedString("detail.audio_downloading", comment: "Downloading the recording from iCloud")
                )
            } else if let failure = playbackFailure,
                      let recording = sortedRecordings.first(where: { $0.id == failure.recordingID }) {
                MiniPlayerNotice(
                    isLoading: false,
                    message: failure.message,
                    onRetry: { togglePlay(recording) },
                    onDismiss: { playbackFailure = nil }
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

    func reportPlaybackFailure(_ error: Error, for recording: Recording) {
        // A load overtaken by stop() or another load is not a failure.
        if error is CancellationError { return }
        playbackFailure = PlaybackFailure(recordingID: recording.id, message: error.localizedDescription)
    }
}
