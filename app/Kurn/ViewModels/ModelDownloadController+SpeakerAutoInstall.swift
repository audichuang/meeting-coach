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
    /// Starts the next missing speaker model, if any. Call again whenever a
    /// download ends; only one model downloads at a time.
    func ensureSpeakerModels(
        settings: AppSettings,
        isRecording: Bool,
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) {
        let signedIn = CoachSignIn.isSignedIn(settings: settings)
        let usesPyannote = settings.diarizationEngine == .fluidAudio && settings.fluidAudioDiarizationModel == .pyannote
        let pyannoteInstalled = usesPyannote && isFluidAudioDiarizationInstalled(.pyannote)
        // Files already on disk only need the consent the pipeline checks; no network involved.
        if signedIn, pyannoteInstalled, !settings.speakerModelsAutoInstallOff, !settings.fluidAudioDiarizationModelsConsented {
            settings.fluidAudioDiarizationModelsConsented = true
        }
        let snapshot = networkPath.snapshot
        let step = SpeakerModelAutoInstall.next(SpeakerModelAutoInstall.State(
            coachSignedIn: signedIn,
            isUITest: arguments.contains { $0.hasPrefix("UI-Testing") },
            optedOut: settings.speakerModelsAutoInstallOff,
            isRecording: isRecording,
            isDownloading: isDownloading,
            networkBlocked: !snapshot.isKnown || LargeTransferPolicy.wifiOnly.blocks(snapshot),
            liveInstalled: isStreamingDiarizationInstalled(),
            postMeetingNeeded: usesPyannote && !pyannoteInstalled,
            failed: speakerAutoInstallFailures
        ))
        if let step { startSpeakerModel(step, settings: settings, automatic: true) }
    }

    /// A tap on a Download button: the tap is the consent, it lifts the
    /// opt-out a delete left behind, and errors are shown.
    func downloadSpeakerModel(_ step: SpeakerModelAutoInstall, settings: AppSettings) {
        guard !isDownloading else { return }
        settings.speakerModelsAutoInstallOff = false
        speakerAutoInstallFailures.remove(step)
        error = nil
        startSpeakerModel(step, settings: settings, automatic: false)
    }

    private func startSpeakerModel(_ step: SpeakerModelAutoInstall, settings: AppSettings, automatic: Bool) {
        switch step {
        case .live:
            download(.streamingDiarization, recordingAs: .streamingDiarization, policy: settings.largeTransferPolicy) { [self] in
                refreshStreamingDiarizationState()
            } cleanup: { [self] in
                refreshStreamingDiarizationState()
                finishSpeakerModel(.live, installed: isStreamingDiarizationReady, automatic: automatic)
            }
        case .postMeeting:
            download(.diarization, recordingAs: .diarization, policy: settings.largeTransferPolicy) {
                settings.fluidAudioDiarizationModel = .pyannote
                settings.fluidAudioDiarizationModelsConsented = true
                settings.diarizationEngine = .fluidAudio
            } cleanup: { [self] in
                finishSpeakerModel(.postMeeting, installed: isFluidAudioDiarizationInstalled(.pyannote), automatic: automatic)
            }
        }
    }

    /// A failed or cancelled run is remembered so the next trigger moves on instead of looping;
    /// an automatic failure stays off-screen (Settings still shows it as failed).
    private func finishSpeakerModel(_ step: SpeakerModelAutoInstall, installed: Bool, automatic: Bool) {
        guard !installed else { return }
        speakerAutoInstallFailures.insert(step)
        if automatic { error = nil }
    }
}
