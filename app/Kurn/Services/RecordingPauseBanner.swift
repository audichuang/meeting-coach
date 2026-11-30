//
//  RecordingPauseBanner.swift
//  Kurn
//
//  Pure presentation model for the recorder's foreground warning/pause banner.
//  Lives below Views/ so every pause reason, resume-failure message and resume
//  button decision is unit-tested without SwiftUI.
//

import Foundation

struct RecordingPauseBanner: Equatable, Sendable {
    struct Input: Equatable, Sendable {
        var state: AudioRecorderState
        var pauseReason: AudioRecorderPauseReason?
        var pausedAt: Date?
        var lastResumeOutcome: AudioRecorderResumeOutcome?
        var routeChangeMessage: String?
        var storageMessage: String?
    }

    let message: String
    let showsResumeAction: Bool

    static func resolve(
        _ input: Input,
        formatTime: (Date) -> String = Self.formatClockTime
    ) -> RecordingPauseBanner? {
        if input.state == .paused {
            if let pausedBanner = resolvePaused(input, formatTime: formatTime) {
                return pausedBanner
            }
            if let storageMessage = input.storageMessage {
                return RecordingPauseBanner(message: storageMessage, showsResumeAction: false)
            }
            return nil
        }

        if let message = input.routeChangeMessage ?? input.storageMessage {
            return RecordingPauseBanner(message: message, showsResumeAction: false)
        }
        return nil
    }

    private static func resolvePaused(
        _ input: Input,
        formatTime: (Date) -> String
    ) -> RecordingPauseBanner? {
        if input.pauseReason == .sinkFailure {
            let message = input.routeChangeMessage ?? NSLocalizedString(
                "recorder.write_failed",
                comment: "Recording paused because captured audio could not be written"
            )
            return RecordingPauseBanner(message: message, showsResumeAction: false)
        }

        if let outcome = input.lastResumeOutcome, outcome.didFail {
            let message = resumeFailedMessage(outcome: outcome, pausedAt: input.pausedAt, formatTime: formatTime)
            return RecordingPauseBanner(message: message, showsResumeAction: true)
        }

        guard let pauseReason = input.pauseReason, pauseReason.isInvoluntary else { return nil }
        let message = involuntaryPauseMessage(
            reason: pauseReason,
            pausedAt: input.pausedAt,
            routeChangeMessage: input.routeChangeMessage,
            formatTime: formatTime
        )
        return RecordingPauseBanner(message: message, showsResumeAction: true)
    }

    private static func resumeFailedMessage(
        outcome: AudioRecorderResumeOutcome,
        pausedAt: Date?,
        formatTime: (Date) -> String
    ) -> String {
        switch outcome {
        case .autoResumeFailed:
            if let pausedAt {
                return String(
                    format: NSLocalizedString(
                        "recorder.banner.auto_resume_failed_at",
                        comment: "Recording interrupted at %@ and could not auto-resume"
                    ),
                    formatTime(pausedAt)
                )
            }
            return NSLocalizedString(
                "recorder.banner.auto_resume_failed",
                comment: "Recording interrupted and could not auto-resume"
            )
        case .failed:
            if let pausedAt {
                return String(
                    format: NSLocalizedString(
                        "recorder.banner.resume_failed_at",
                        comment: "Recording paused at %@ and resume failed"
                    ),
                    formatTime(pausedAt)
                )
            }
            return NSLocalizedString(
                "recorder.banner.resume_failed",
                comment: "Could not resume recording"
            )
        case .resumed, .autoResumed:
            return ""
        }
    }

    private static func involuntaryPauseMessage(
        reason: AudioRecorderPauseReason,
        pausedAt: Date?,
        routeChangeMessage: String?,
        formatTime: (Date) -> String
    ) -> String {
        switch reason {
        case .audioInterruption:
            if let pausedAt {
                return String(
                    format: NSLocalizedString(
                        "recorder.banner.interrupted_at",
                        comment: "Recording interrupted at %@, paused"
                    ),
                    formatTime(pausedAt)
                )
            }
            return NSLocalizedString("recorder.banner.interrupted", comment: "Recording interrupted, paused")
        case .routeChanged:
            if let pausedAt {
                return String(
                    format: NSLocalizedString(
                        "recorder.banner.route_lost_at",
                        comment: "Recording paused at %@ after input device changed"
                    ),
                    formatTime(pausedAt)
                )
            }
            return routeChangeMessage ?? NSLocalizedString(
                "recorder.route_changed",
                comment: "Recording paused after audio route change"
            )
        case .engineRecoveryFailed, .engineRestartFailed:
            if let pausedAt {
                return String(
                    format: NSLocalizedString(
                        "recorder.banner.engine_stalled_at",
                        comment: "Recording paused at %@ because audio capture stopped"
                    ),
                    formatTime(pausedAt)
                )
            }
            return routeChangeMessage ?? NSLocalizedString(
                "recorder.engine_stalled",
                comment: "Recording paused because the system stopped the audio engine"
            )
        case .captureStalled:
            if let pausedAt {
                return String(
                    format: NSLocalizedString(
                        "recorder.banner.capture_stalled_at",
                        comment: "Recording paused at %@ because audio frames stopped writing"
                    ),
                    formatTime(pausedAt)
                )
            }
            return routeChangeMessage ?? NSLocalizedString(
                "recorder.capture_stalled",
                comment: "Recording paused because frames stopped reaching the file"
            )
        case .sinkFailure:
            return routeChangeMessage ?? NSLocalizedString(
                "recorder.write_failed",
                comment: "Recording paused because captured audio could not be written"
            )
        case .userToggle, .watchCommand:
            return ""
        }
    }

    static func formatClockTime(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .shortened)
    }
}
