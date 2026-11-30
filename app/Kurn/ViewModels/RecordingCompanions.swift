//
//  RecordingCompanions.swift
//  Kurn
//
//  Everything that rides along a recording without being its audio: the live
//  transcript, live speaker labels, the meeting coach and the paper notes.
//  Owns the order they start, stop and are thrown away in, which used to be
//  spread over `RecorderViewModel`'s start, stop, cancel and failed-start
//  paths. None of it may affect the capture: every call here is best-effort
//  and returns nothing the recorder has to handle.
//

import AVFoundation
import Foundation
import KurnCore
import SwiftData

@MainActor
final class RecordingCompanions {
    let liveTranscription: LiveTranscriptionService
    let liveDiarizer: LiveSpeakerDiarizationService?
    let coach: MeetingCoachSession?
    let paperNotes: PaperNoteSession
    /// Whether the live preview (or the coach's cloud transcriber) runs at all.
    let isLiveTranscriptionEnabled: Bool

    private let liveModelsConsented: Bool
    private let liveModel: FluidAudioLiveModel
    private let largeTransferPolicy: LargeTransferPolicy
    private let elapsed: @MainActor @Sendable () -> TimeInterval
    private var liveStartTask: Task<Void, Never>?

    init(
        meeting: Meeting,
        modelContext: ModelContext,
        options: RecorderOptions,
        recorder: AudioRecorderService,
        liveTranscription: LiveTranscriptionService?,
        liveDiarizer: LiveSpeakerDiarizationService?,
        coachSession: MeetingCoachSession?,
        paperNoteSession: PaperNoteSession?
    ) {
        let elapsed: @MainActor @Sendable () -> TimeInterval = { [weak recorder] in recorder?.elapsed ?? 0 }
        self.elapsed = elapsed
        self.paperNotes = paperNoteSession ?? PaperNoteSession(meeting: meeting, modelContext: modelContext, elapsed: elapsed)
        let hasCoach = coachSession != nil || options.coach != nil
        if let coachSession {
            self.coach = coachSession
            self.liveTranscription = liveTranscription ?? coachSession.makeLiveTranscription()
            self.liveDiarizer = liveDiarizer
        } else if let coachConfiguration = options.coach {
            let diarizer = liveDiarizer ?? LiveSpeakerDiarizationService()
            let session = MeetingCoachSession(
                meeting: meeting,
                modelContext: modelContext,
                configuration: coachConfiguration,
                speakerLookup: { [weak diarizer] start, end in
                    diarizer?.dominantSpeaker(from: start, to: end)
                },
                elapsed: elapsed
            )
            self.coach = session
            self.liveTranscription = liveTranscription ?? session.makeLiveTranscription()
            self.liveDiarizer = diarizer
        } else {
            self.coach = nil
            self.liveTranscription = liveTranscription ?? LiveTranscriptionService()
            self.liveDiarizer = nil
        }
        self.isLiveTranscriptionEnabled = options.liveTranscriptionEnabled || hasCoach
        self.liveModelsConsented = options.liveTranscriptionModelsConsented || hasCoach
        self.liveModel = hasCoach ? .automatic : options.liveTranscriptionModel
        self.largeTransferPolicy = options.largeTransferPolicy
        if isLiveTranscriptionEnabled {
            // Capture the services directly (not via `self`) so this closure,
            // invoked on the tap's real-time render thread, isn't inferred as
            // main-actor isolated — `append` is `nonisolated` precisely so it
            // can be called from there.
            let live = self.liveTranscription
            let diarizer = self.liveDiarizer
            recorder.onAudioBuffer = { buffer in
                live.append(buffer)
                diarizer?.append(buffer)
            }
        }
    }

    /// Called once the recording row exists, before capture starts: the coach and the notes
    /// attach first, then the live engines load alongside the capture.
    func begin(recordingID: UUID, language: MeetingLanguage) {
        coach?.begin(recordingID: recordingID)
        paperNotes.begin(recordingID: recordingID)
        guard isLiveTranscriptionEnabled, liveModelsConsented else { return }
        let live = liveTranscription
        let diarizer = liveDiarizer
        let coach = self.coach
        let consented = liveModelsConsented
        let policy = largeTransferPolicy
        let model = liveModel
        liveStartTask = Task { @MainActor in
            async let liveStart: Void = live.start(language: language, modelsConsented: consented, policy: policy, model: model)
            async let diarizerStart: Void = diarizer?.start(onUpdate: { [weak coach] in
                coach?.refreshUnlabeledSegments()
            }) ?? ()
            _ = await (liveStart, diarizerStart)
        }
    }

    /// Waits until the live engines have started or given up.
    func awaitLiveStart() async {
        await liveStartTask?.value
    }

    /// The recording was saved: notes flush in the background, then the live engines stop
    /// (diarizer first, so the coach's last segments still get labels) and the coach finishes.
    /// Returns at once; the router's stop command cannot await.
    func finish(at end: TimeInterval) {
        paperNotes.finishInBackground()
        stopLive(at: end, discarding: coach?.isCancelled ?? false)
    }

    /// Stop with no recording to save (nothing was active): only the live engines.
    func stopLiveOnly(at end: TimeInterval) {
        stopLive(at: end, discarding: false)
    }

    /// The recording is being thrown away (too short, or failed before any audio): the coach
    /// and notes drop their work at once; a later `finish` then tears the live engines down
    /// without finishing them.
    func discard() {
        coach?.cancel()
        paperNotes.cancel()
    }

    /// User cancel: everything is thrown away now.
    func cancel(at end: TimeInterval) {
        discard()
        stopLive(at: end, discarding: true)
    }

    /// Capture failed to start. Stops the live engines before and again after their start
    /// finishes, because a start still in flight would otherwise come up after the stop.
    func finishAfterFailedStart() async {
        let discarding = coach?.isCancelled ?? true
        if isLiveTranscriptionEnabled {
            await liveTranscription.stop(discarding: discarding)
            await liveDiarizer?.stop(discarding: discarding)
        }
        await liveStartTask?.value
        if isLiveTranscriptionEnabled {
            await liveTranscription.stop(discarding: discarding)
            await liveDiarizer?.stop(discarding: discarding)
        }
        if !discarding { await coach?.finish(at: elapsed()) }
    }

    /// Captures the services, not `self`, so finishing the engines never keeps the
    /// recorder's view model alive past teardown.
    private func stopLive(at end: TimeInterval, discarding: Bool) {
        guard isLiveTranscriptionEnabled else { return }
        let live = liveTranscription
        let diarizer = liveDiarizer
        if discarding {
            // Coach work was already cancelled synchronously; only tear down the live engines.
            Task {
                await live.stop(discarding: true)
                await diarizer?.stop(discarding: true)
            }
            return
        }
        let coach = self.coach
        Task {
            await diarizer?.stop(discarding: false, onUpdate: { [weak coach] in
                coach?.refreshUnlabeledSegments()
            })
            await live.stop()
            await coach?.finish(at: end, discarding: false)
        }
    }
}
