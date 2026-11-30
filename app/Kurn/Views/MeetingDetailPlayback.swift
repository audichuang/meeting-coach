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

/// A recording whose audio could not be loaded, kept for the mini player's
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
                MiniPlayerBar(context: context) { showingNowPlaying = true }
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

    /// Full-width fade behind the mini player, so content scrolling under it
    /// fades out instead of showing through around and below the capsule.
    var miniPlayerFade: some View {
        LinearGradient(
            stops: [.init(color: Theme.background.opacity(0), location: 0),
                    .init(color: Theme.background.opacity(0.9), location: 0.45),
                    .init(color: Theme.background, location: 1)],
            startPoint: .top,
            endPoint: .bottom
        )
        .ignoresSafeArea(edges: .bottom)
        .allowsHitTesting(false)
    }

    @ViewBuilder
    var nowPlayingSheet: some View {
        if let context = nowPlayingContext {
            NowPlayingView(context: context)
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
