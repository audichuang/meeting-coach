import SwiftUI

/// The only transcript view that observes the 0.1 s clock. A stable
/// highlight/anchor pair does not publish a change, even through silence.
struct ActiveSegmentTracker: View {
    let player: AudioPlayerService
    let fileName: String
    let timeline: PlaybackTimeline
    let onChange: (TranscriptPlaybackPosition) -> Void

    var body: some View {
        let time = player.loadedFileName == fileName ? player.currentTime : nil
        let position = timeline.transcriptPosition(at: time)
        Color.clear.onChange(of: position, initial: true) { _, new in onChange(new) }
    }
}
