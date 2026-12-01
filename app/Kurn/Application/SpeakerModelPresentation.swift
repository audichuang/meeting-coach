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
    case downloading(percent: Int)
    case installed
    case failed

    /// `failed` only counts while nothing is installed or downloading: the
    /// controller's `error` is shared by every download, so a stale one must
    /// not mark an installed model as broken.
    init(isInstalled: Bool, isDownloading: Bool, fraction: Double?, hasFailed: Bool) {
        if isInstalled {
            self = .installed
        } else if isDownloading {
            self = .downloading(percent: Int(((fraction ?? 0) * 100).rounded()).clamped(to: 0...100))
        } else if hasFailed {
            self = .failed
        } else {
            self = .notInstalled
        }
    }

    /// The post-meeting row reflects only its own model set: an unrelated download
    /// (VAD, sherpa-onnx, the other diarization model) must not show on it.
    static func postMeeting(
        model: FluidAudioDiarizationModel,
        isInstalled: Bool,
        downloadingModel: ModelSet?,
        failedModelSet: ModelSet?,
        fraction: Double?
    ) -> SpeakerModelStatus {
        SpeakerModelStatus(
            isInstalled: isInstalled,
            isDownloading: downloadingModel == model.requiredModelSet,
            fraction: fraction,
            hasFailed: failedModelSet == model.requiredModelSet
        )
    }

    var label: String {
        switch self {
        case .notInstalled: return NSLocalizedString("speaker.status.not_installed", comment: "Model not downloaded")
        case .downloading(let percent):
            return String(format: NSLocalizedString("speaker.status.downloading", comment: "Download progress percent"), percent)
        case .installed: return NSLocalizedString("speaker.status.installed", comment: "Model installed")
        case .failed: return NSLocalizedString("speaker.status.failed", comment: "Download failed")
        }
    }

    var canDownload: Bool { self == .notInstalled || self == .failed }

    /// The real size when it is known; never an invented estimate.
    static func sizeText(bytes: Int64?) -> String {
        guard let bytes, bytes > 0 else {
            return NSLocalizedString("speaker.size.unknown", comment: "Size not known before download")
        }
        return String(
            format: NSLocalizedString("speaker.size.format", comment: "Model size"),
            ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        )
    }
}

private extension Int {
    func clamped(to range: ClosedRange<Int>) -> Int { Swift.min(Swift.max(self, range.lowerBound), range.upperBound) }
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
