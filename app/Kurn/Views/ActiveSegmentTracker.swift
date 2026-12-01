import SwiftUI

/// The only transcript view that observes the 0.1 s clock. A stable segment ID
/// does not publish a change (including on repeated ticks in a silent gap).
struct ActiveSegmentTracker: View {
    let player: AudioPlayerService
    let fileName: String
    let timeline: PlaybackTimeline
    var includesPausedStart = false
    let onChange: (UUID?) -> Void

    var body: some View {
        let time = player.currentTime
        let id = player.loadedFileName == fileName && (includesPausedStart || player.isPlaying || time > 0)
            ? timeline.activeSegmentID(at: time) : nil
        Color.clear.onChange(of: id, initial: true) { _, new in onChange(new) }
    }
}
