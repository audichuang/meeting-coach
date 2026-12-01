//
//  SpeakerModelPresentation.swift
//  Kurn
//
//  Pure decisions behind the "Speaker labels" screen, the one-time download
//  prompt and the language grouping of the on-device ASR picker. Kept out of
//  the views so they are unit-testable.
//

import Foundation
import KurnCore

/// The state of one speaker model (live or post-meeting) as shown to the user.
enum SpeakerModelStatus: Equatable {
    case notInstalled
    case preparing
    case downloading(percent: Int?)
    case compiling
    case verifying
    case installed
    case interrupted
    case failed
    case needsRepair

    init(progress: ModelDownloadStatus) {
        switch progress.phase {
        case .preparing: self = .preparing
        case .compiling: self = .compiling
        case .verifying: self = .verifying
        case .downloading:
            self = .downloading(percent: progress.fractionCompleted.map { Int((min(1, max(0, $0)) * 100).rounded()) })
        }
    }

    var label: String {
        switch self {
        case .notInstalled: NSLocalizedString("speaker.status.not_installed", comment: "")
        case .preparing: NSLocalizedString("settings.model_download.preparing", comment: "")
        case .downloading(nil): NSLocalizedString("settings.model_download.downloading", comment: "")
        case .downloading(let percent?):
            String(format: NSLocalizedString("speaker.status.downloading", comment: ""), percent)
        case .compiling: NSLocalizedString("speaker.status.compiling", comment: "")
        case .verifying: NSLocalizedString("speaker.status.verifying", comment: "")
        case .installed: NSLocalizedString("speaker.status.installed", comment: "")
        case .failed: NSLocalizedString("speaker.status.failed", comment: "")
        case .interrupted: NSLocalizedString("speaker.status.interrupted", comment: "")
        case .needsRepair: NSLocalizedString("speaker.status.repair", comment: "")
        }
    }

    var canDownload: Bool { [.notInstalled, .failed, .interrupted, .needsRepair].contains(self) }

    var actionLabel: String {
        switch self {
        case .failed: NSLocalizedString("chat.retry", comment: "")
        case .interrupted: NSLocalizedString("recorder.resume", comment: "")
        case .needsRepair: NSLocalizedString("speaker.action.repair", comment: "")
        default: NSLocalizedString("settings.coach.speaker_model_download", comment: "")
        }
    }

    /// The real size when it is known; never an invented estimate.
    static func sizeText(bytes: Int64?, approximate: Bool = false) -> String {
        guard let bytes, bytes > 0 else {
            return NSLocalizedString("speaker.size.unknown", comment: "Size not known before download")
        }
        return String(
            format: NSLocalizedString(approximate ? "speaker.size.approximate" : "speaker.size.format", comment: "Model size"),
            ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        )
    }
}

/// The speaker models a signed-in coach user gets without being asked, and which one to fetch next.
enum SpeakerModelAutoInstall: Hashable {
    /// Live labels while recording (Sortformer).
    case live
    /// Post-meeting diarization of the saved audio (Pyannote).
    case postMeeting

    struct State {
        var coachSignedIn: Bool
        var isUITest: Bool
        /// The user deleted a speaker model; only a manual Download lifts it.
        var optedOut: Bool
        var isRecording: Bool
        var isDownloading: Bool
        /// Cellular, Low Data Mode or an unknown path: unprompted downloads wait for Wi-Fi.
        var networkBlocked: Bool
        var liveInstalled: Bool
        /// Pyannote is the selected diarizer but its files are missing; another engine the user picked is left alone.
        var postMeetingNeeded: Bool
        var failed: Set<SpeakerModelAutoInstall>
    }

    static func next(_ state: State) -> SpeakerModelAutoInstall? {
        guard state.coachSignedIn, !state.isUITest, !state.optedOut, !state.isRecording,
              !state.isDownloading, !state.networkBlocked else { return nil }
        if !state.liveInstalled && !state.failed.contains(.live) { return .live }
        if state.postMeetingNeeded && !state.failed.contains(.postMeeting) { return .postMeeting }
        return nil
    }
}

/// Splits the on-device ASR models by whether they handle the meeting language,
/// so the unsupported ones sit under their own heading instead of being dropped.
/// The current selection stays in the list, in whichever group it belongs to.
enum ASRModelGrouping {
    static func split(
        _ models: [FluidAudioASRModel],
        language: MeetingLanguage
    ) -> (supported: [FluidAudioASRModel], unsupported: [FluidAudioASRModel]) {
        (models.filter { $0.supports(language) }, models.filter { !$0.supports(language) })
    }
}
