//
//  ModelDownloadController+SpeakerAutoInstall.swift
//  Kurn
//
//  A signed-in coach user gets both on-device speaker models without being
//  asked (decisions.md 2026-12-01): OpenAI has no speaker labels, so the
//  live labels and the post-meeting diarization run on the device. Automatic
//  runs are Wi-Fi only and silent on failure; Settings shows the state and
//  offers a manual retry, which shows errors as usual.
//

import Foundation
import KurnCore

extension ModelDownloadController {
    var hasPendingModelDialog: Bool {
        pendingModelDeletion != nil || showingStreamingDiarizationDeleteConfirm || showingStreamingDiarizationConsent
            || showingASRConsent || showingBatchASRConsent || showingDiarizationConsent || showingSherpaOnnxConsent
            || showingVADConsent || showingWhisperCppConsent || showingWhisperCppModelChoice || showingFluidAudioModelConsent
    }

    /// Starts the next missing speaker model, if any. Call again whenever a
    /// download ends; only one model downloads at a time.
    func ensureSpeakerModels(
        settings: AppSettings,
        isRecording: Bool,
        arguments: [String] = ProcessInfo.processInfo.arguments,
        now: Date = Date()
    ) {
        #if DEBUG
        if debugDownloadStateActive { return }
        #endif
        guard !isDownloading, !isRecording, !hasPendingModelDialog else { return }
        let signedIn = CoachSignIn.isSignedIn(settings: settings)
        let usesPyannote = settings.diarizationEngine == .fluidAudio && settings.fluidAudioDiarizationModel == .pyannote
        let pyannoteInstalled = status(for: .diarization) == .installed
        if signedIn, usesPyannote, pyannoteInstalled, !settings.speakerModelsAutoInstallOff, !settings.fluidAudioDiarizationModelsConsented {
            settings.fluidAudioDiarizationModelsConsented = true
        }
        let snapshot = networkPath.snapshot
        let step = SpeakerModelAutoInstall.next(SpeakerModelAutoInstall.State(
            coachSignedIn: signedIn,
            isUITest: arguments.contains { $0.hasPrefix("UI-Testing") },
            optedOut: settings.speakerModelsAutoInstallOff,
            isRecording: isRecording,
            isDownloading: isDownloading,
            networkBlocked: !snapshot.isKnown || !snapshot.isWifi || LargeTransferPolicy.wifiOnly.blocks(snapshot),
            liveInstalled: isStreamingDiarizationReady,
            postMeetingNeeded: usesPyannote && !pyannoteInstalled,
            failed: Set([SpeakerModelAutoInstall.live, .postMeeting].filter { step in
                guard let issue = issues[step.set] else { return false }
                return issue.retryAfter.map { $0 > now } ?? true
            })
        ))
        if let step { startSpeakerModel(step, settings: settings, automatic: true) }
    }

    /// A tap on a Download button: the tap is the consent, it lifts the
    /// opt-out a delete left behind, and errors are shown.
    func downloadSpeakerModel(_ step: SpeakerModelAutoInstall, settings: AppSettings) {
        guard !isDownloading else { return }
        settings.speakerModelsAutoInstallOff = false
        error = nil
        startSpeakerModel(step, settings: settings, automatic: false)
    }

    private func startSpeakerModel(_ step: SpeakerModelAutoInstall, settings: AppSettings, automatic: Bool) {
        let set = step.set
        download(set, recordingAs: set.group, policy: automatic ? .wifiOnly : settings.largeTransferPolicy,
                 automatic: automatic) {
            if step == .postMeeting {
                settings.fluidAudioDiarizationModel = .pyannote
                settings.fluidAudioDiarizationModelsConsented = true
                settings.diarizationEngine = .fluidAudio
            }
        }
    }

    var nextSpeakerRetry: Date? {
        [.streamingDiarization, .diarization].compactMap { issues[$0]?.retryAfter }.filter { $0 > Date() }.min()
    }
}

extension SpeakerModelAutoInstall {
    var set: ModelSet { self == .live ? .streamingDiarization : .diarization }
}
