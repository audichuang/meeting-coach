//
//  PlaybackTransport.swift
//  Kurn
//
//  The arithmetic behind the player's transport controls, kept apart from
//  `AVAudioPlayer` so it can be exercised without loading audio: which speeds
//  the pill cycles through and in what order, how a seek target is clamped to
//  the file, and how a relative skip resolves to an absolute position.
//

import Foundation

/// Reason audio playback cannot start or resume right now.
enum PlaybackBlockReason: Equatable, Sendable {
    case recordingInProgress

    var message: String {
        switch self {
        case .recordingInProgress:
            return NSLocalizedString(
                "playback.blocked_while_recording",
                comment: "Shown when the user tries to play audio while a recording session is active"
            )
        }
    }
}

/// What the play button does for a recording, decided before any side effect.
enum PlayToggleAction: Equatable {
    case pause, resume, load, ignore
}

enum PlaybackTransport {
    /// Pausing must always work; only starting or reloading is blocked while the
    /// enhanced copy renders (the player would otherwise open a half-written file).
    static func toggleAction(loadedHere: Bool, isPlaying: Bool, isEnhancing: Bool) -> PlayToggleAction {
        if loadedHere && isPlaying { return .pause }
        if isEnhancing { return .ignore }
        return loadedHere ? .resume : .load
    }

    /// A finished enhancement render may only swap the variant if the recording
    /// it was rendered for is still the one loaded.
    static func shouldReload(loadedFileName: String?, for fileName: String) -> Bool {
        loadedFileName == fileName
    }

    /// Whether `stop()` may hand the shared audio session back: only if this
    /// player took it, and never from under a live recording session.
    static func shouldDeactivateSession(playerActivated: Bool, recordingActive: Bool) -> Bool {
        playerActivated && !recordingActive
    }

    /// Playback switches `AVAudioSession` to `.playback`, which would interrupt
    /// a live minimized recording. Block playback whenever either the app's
    /// recording session controller or `RecordingCommandRouter` reports an
    /// active recording.
    static func blockReason(
        sessionActive: Bool,
        routerHasActiveSession: Bool = false
    ) -> PlaybackBlockReason? {
        (sessionActive || routerHasActiveSession) ? .recordingInProgress : nil
    }

    /// Speeds the user can cycle through, mirroring WhatsApp's voice-note control.
    static let rateOptions: [Float] = [1.0, 1.5, 2.0, 0.5]

    /// The speed after `rate` in `rateOptions`, wrapping around. A rate that is
    /// not one of the options (e.g. restored from an older build) restarts the
    /// cycle from the second option, as if the current speed were 1.0.
    static func nextRate(after rate: Float, options: [Float] = rateOptions) -> Float {
        let index = options.firstIndex(of: rate) ?? 0
        return options[(index + 1) % options.count]
    }

    /// `time` clamped to `0...duration`. A non-finite or negative duration
    /// clamps to zero rather than producing a NaN position.
    static func clampedPosition(_ time: TimeInterval, duration: TimeInterval) -> TimeInterval {
        let upper = duration.isFinite ? max(0, duration) : 0
        return max(0, min(time, upper))
    }

    /// The absolute position reached by moving `interval` seconds (negative goes
    /// back) from `currentTime`, clamped to the file.
    static func skippedPosition(
        from currentTime: TimeInterval,
        by interval: TimeInterval,
        duration: TimeInterval
    ) -> TimeInterval {
        clampedPosition(currentTime + interval, duration: duration)
    }
}
