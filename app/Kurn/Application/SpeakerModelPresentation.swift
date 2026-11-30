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

/// When to offer the live speaker model once, as a dismissible card in the meetings list.
enum SpeakerModelPrompt {
    static func isVisible(coachSignedIn: Bool, modelInstalled: Bool, dismissed: Bool, isRecording: Bool) -> Bool {
        coachSignedIn && !modelInstalled && !dismissed && !isRecording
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
