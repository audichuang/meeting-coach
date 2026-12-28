//
//  RecorderViewModel.swift
//  Kurn
//
//  Drives RecorderView: owns the AudioRecorderService, surfaces permission and
//  error state, and persists a finished segment as a `Recording` in SwiftData.
//

import AVFoundation
import Foundation
import KurnCore
import Observation
import os
import SwiftData
import UIKit

/// Recording-preference bundle for `RecorderViewModel.init`, grouping
/// settings-derived options so the initializer doesn't accumulate a
/// parameter per preference.
struct RecorderOptions {
    var micPickup: MicPickup = .wholeRoom
    var audioQuality: AudioQuality = .high
    var alwaysUseBuiltInMic: Bool = false
    var liveTranscriptionEnabled: Bool = false
    var liveTranscriptionModelsConsented: Bool = false
    var largeTransferPolicy: LargeTransferPolicy = .wifiOnly
    var hideLiveActivityMeetingTitle: Bool = true
    var notifyOnRecordingInterruption: Bool = true
    var liveTranscriptionModel: FluidAudioLiveModel = .default
    /// Set when the meeting coach runs: it replaces the on-device live preview
    /// with the cloud transcriber.
    var coach: MeetingCoachConfiguration?
}

/// One entry in the microphone picker shown before recording starts when more
/// than one input is available and `alwaysUseBuiltInMic` is off.
struct MicInputOption: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let isBuiltIn: Bool
}

@MainActor
@Observable
final class RecorderViewModel {
    let recorder: AudioRecorderService
    let companions: RecordingCompanions
    var liveTranscription: LiveTranscriptionService { companions.liveTranscription }
    var liveDiarizer: LiveSpeakerDiarizationService? { companions.liveDiarizer }
    var coach: MeetingCoachSession? { companions.coach }
    var paperNotes: PaperNoteSession { companions.paperNotes }

    var error: AppError?
    var permissionDenied = false
    /// Set once a recording has been saved so the view can dismiss.
    var didSaveRecording = false
    /// True while `startRecording()` is setting up the audio session/engine
    /// (including any Bluetooth-route retry) but recording hasn't begun yet —
    /// `recorder.state` stays `.idle` for that whole window, so the view needs
    /// this separate flag to show a "connecting" cue instead of looking stuck.
    private(set) var isStarting = false
    /// Candidate inputs awaiting the user's choice before recording starts;
    /// empty once resolved — either the user picked one, only one input was
    /// available, or `alwaysUseBuiltInMic` skipped the prompt entirely.
    private(set) var micChoices: [MicInputOption] = []

    private let meeting: Meeting
    private let modelContext: ModelContext
    private let defaultMode: TranscriptionMode
    private let alwaysUseBuiltInMic: Bool
    private let hideLiveActivityMeetingTitle: Bool
    private let notifyOnRecordingInterruption: Bool
    private let fileFinalizer: any RecordingFileFinalizing
    private let lifecycleSaver: any RecordingLifecycleSaving
    private let notificationCoordinator: RecordingNotificationCoordinator
    private let isInBackground: @MainActor () -> Bool
    private let photoWriter: (Data, UUID) throws -> String
    private let photoDeleter: (String) -> Void
    private var activeRecording: Recording?
    private var cancellationRequested = false
    private var micChoiceContinuation: CheckedContinuation<String?, Never>?
    private var finishAfterErrorDismissal = false
    private let lockScreenController = LockScreenRecordingController()
    /// Test seam: the Live Activity controller itself is not observable without ActivityKit.
    private let alertLiveActivityOverride: (@MainActor () -> Void)?
    /// Invoked once a recording is actually persisted (not on the "ignored"
    /// no-result/too-short paths, and not on a save failure) — lets the caller
    /// bump the local usage counter without threading `AppSettings` through
    /// this view model.
    private let onRecordingSaved: () -> Void

    init(
        meeting: Meeting,
        modelContext: ModelContext,
        defaultMode: TranscriptionMode,
        options: RecorderOptions = RecorderOptions(),
        recorder: AudioRecorderService = AudioRecorderService(),
        liveTranscription: LiveTranscriptionService? = nil,
        liveDiarizer: LiveSpeakerDiarizationService? = nil,
        coachSession: MeetingCoachSession? = nil,
        paperNoteSession: PaperNoteSession? = nil,
        fileFinalizer: any RecordingFileFinalizing = RecordingFileFinalizer(),
        lifecycleSaver: any RecordingLifecycleSaving = ModelContextRecordingLifecycleSaver(),
        notificationCoordinator: RecordingNotificationCoordinator = RecordingNotificationCoordinator(),
        isInBackground: @escaping @MainActor () -> Bool = { UIApplication.shared.applicationState == .background },
        alertLiveActivity: (@MainActor () -> Void)? = nil,
        photoWriter: @escaping (Data, UUID) throws -> String = { try PhotoFileStore.write($0, recordingID: $1) },
        photoDeleter: @escaping (String) -> Void = PhotoFileStore.delete,
        onRecordingSaved: @escaping () -> Void = {}
    ) {
        self.meeting = meeting
        self.modelContext = modelContext
        self.defaultMode = defaultMode
        self.recorder = recorder
        self.companions = RecordingCompanions(
            meeting: meeting,
            modelContext: modelContext,
            options: options,
            recorder: recorder,
            liveTranscription: liveTranscription,
            liveDiarizer: liveDiarizer,
            coachSession: coachSession,
            paperNoteSession: paperNoteSession
        )
        self.fileFinalizer = fileFinalizer
        self.lifecycleSaver = lifecycleSaver
        self.notificationCoordinator = notificationCoordinator
        self.isInBackground = isInBackground
        self.alertLiveActivityOverride = alertLiveActivity
        self.photoWriter = photoWriter
        self.photoDeleter = photoDeleter
        self.alwaysUseBuiltInMic = options.alwaysUseBuiltInMic
        self.hideLiveActivityMeetingTitle = options.hideLiveActivityMeetingTitle
        self.notifyOnRecordingInterruption = options.notifyOnRecordingInterruption
        self.onRecordingSaved = onRecordingSaved
        self.recorder.micPickup = options.micPickup
        self.recorder.audioBitRate = options.audioQuality.bitRate
        self.recorder.forceBuiltInMic = options.alwaysUseBuiltInMic
        self.recorder.onStateChanged = { [weak self] state, elapsed in
            guard let self else { return }
            if state == .paused {
                self.paperNotes.requestFlush()
            }
            self.lockScreenController.update(
                state: state,
                elapsed: elapsed,
                highlightCount: self.recorder.highlights.count
            )
            self.pushWatchState(state: state, elapsed: elapsed)
            if state == .paused {
                if self.recorder.pauseReason?.isInvoluntary == true { self.interruptionBegan() }
            } else {
                self.notificationCoordinator.interruptionEnded()
            }
        }
        self.recorder.onResumeAttempted = { [weak self] outcome in
            if outcome.didFail { self?.interruptionBegan() }
        }
        self.recorder.onFreshnessRenewed = { [weak self] staleDate in
            guard let self else { return }
            self.lockScreenController.renewFreshness(
                elapsed: self.recorder.elapsed,
                highlightCount: self.recorder.highlights.count,
                staleDate: staleDate
            )
        }
        // Marking a highlight doesn't change `state`/`elapsed`, so
        // `onStateChanged` above never fires for it — this is the only signal
        // that re-pushes the updated count to the Lock Screen and the Watch.
        self.recorder.onHighlightAdded = { [weak self] _ in
            guard let self else { return }
            self.lockScreenController.updateHighlightCount(
                state: self.recorder.state,
                elapsed: self.recorder.elapsed,
                highlightCount: self.recorder.highlights.count
            )
            self.pushWatchState(state: self.recorder.state, elapsed: self.recorder.elapsed)
        }
    }

    var livePartialText: String { liveTranscription.partialText }
    var isLiveTranscriptionActive: Bool { liveTranscription.isActive }
    var isLiveTranscriptionLoading: Bool { liveTranscription.isLoading }
    var isLiveTranscriptionUnavailable: Bool { liveTranscription.isUnavailable }
    /// True whenever the recorder was launched with the live preview enabled —
    /// drives whether the UI reserves space for the preview area (loading,
    /// listening, or unavailable messages) even before models finish loading.
    var isLiveTranscriptionRequested: Bool { companions.isLiveTranscriptionEnabled }

    private func pushWatchState(state: AudioRecorderService.State, elapsed: TimeInterval) {
        PhoneSessionController.shared.pushState(
            state: state,
            meetingTitle: displayTitle,
            accumulatedElapsed: elapsed,
            referenceDate: Date(),
            isAvailable: state != .idle,
            highlightCount: recorder.highlights.count
        )
    }

    /// Meeting title shown on the Lock Screen Live Activity and the paired
    /// Watch — both are glanceable surfaces, so both honor the same
    /// redaction setting.
    private var displayTitle: String {
        hideLiveActivityMeetingTitle
            ? NSLocalizedString("recording.live_activity.generic_title", comment: "Generic Live Activity title")
            : meeting.title
    }

    var state: AudioRecorderService.State { recorder.state }
    var level: Float { recorder.level }
    var elapsed: TimeInterval { recorder.elapsed }
    var pauseReason: AudioRecorderPauseReason? { recorder.pauseReason }
    var pausedAt: Date? { recorder.pausedAt }
    var lastResumeOutcome: AudioRecorderResumeOutcome? { recorder.lastResumeOutcome }
    var hasInvoluntaryPause: Bool {
        recorder.state == .paused
            && (recorder.pauseReason?.isInvoluntary == true || recorder.lastResumeOutcome?.didFail == true)
    }
    var pauseBanner: RecordingPauseBanner? {
        RecordingPauseBanner.resolve(RecordingPauseBanner.Input(
            state: recorder.state,
            pauseReason: recorder.pauseReason,
            pausedAt: recorder.pausedAt,
            lastResumeOutcome: recorder.lastResumeOutcome,
            routeChangeMessage: recorder.routeChangeMessage,
            storageMessage: recorder.storageState.userMessage
        ))
    }
    var routeMessage: String? { pauseBanner?.message ?? recorder.routeChangeMessage ?? recorder.storageState.userMessage }
    var highlightCount: Int { recorder.highlights.count }

    /// Editable meeting title, surfaced as the recorder's "Add title…" field.
    var meetingTitle: String {
        get { meeting.title }
        set { meeting.title = newValue }
    }

    /// Entry point from the recorder sheet: resolve which microphone to use —
    /// asking the user via `micChoices` when more than one input is available
    /// and Settings isn't forcing the built-in mic — then begin recording.
    func prepareToRecord() async {
        guard !isStarting else { return }
        isStarting = true
        defer { isStarting = false }
        if !alwaysUseBuiltInMic {
            let session = AVAudioSession.sharedInstance()
            // `availableInputs` only lists a Bluetooth accessory once the
            // session's category allows Bluetooth HFP input. On a fresh
            // launch the session is still at its default category (no
            // recording has configured it yet), so without this the very
            // first recording only ever sees the built-in mic and silently
            // skips the picker — setting the category here (without
            // activating) is enough for the query below to see a connected
            // accessory too, even before `AudioRecorderService` runs its own
            // (activating) `configureSession`.
            try? session.setCategory(
                .playAndRecord,
                mode: .default,
                options: [.defaultToSpeaker, .allowBluetoothHFP]
            )
            let inputs = session.availableInputs ?? []
            if inputs.count > 1 {
                AppLog.recorderUI.atDebug.debug("prepareToRecord: \(inputs.count, privacy: .public) inputs available, asking user")
                let uid = await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
                    storeMicChoiceContinuation(continuation)
                    micChoices = inputs.map {
                        MicInputOption(id: $0.uid, name: $0.portName, isBuiltIn: $0.portType == .builtInMic)
                    }
                }
                recorder.preferredInputUID = uid
            }
        }
        await startRecording()
    }

    /// Resolve the pending microphone choice (or `nil` to defer to the system
    /// default) and unblock `prepareToRecord()`. Called from the picker UI,
    /// including its cancel/dismiss path.
    func chooseMic(uid: String?) {
        micChoices = []
        micChoiceContinuation?.resume(returning: uid)
        micChoiceContinuation = nil
    }

    /// Stores `continuation` as the pending mic choice, first resolving any
    /// continuation already pending (to `nil`, "use the system default") so
    /// a second concurrent request can never silently leak the first —
    /// nothing would otherwise ever resume it, hanging that earlier call
    /// forever (H8 PR 18). `internal` rather than `private` so `KurnTests`
    /// can drive it directly: the real trigger
    /// (`AVAudioSession.availableInputs.count > 1`) isn't reproducible
    /// against the simulator's single built-in mic.
    func storeMicChoiceContinuation(_ continuation: CheckedContinuation<String?, Never>) {
        if let stale = micChoiceContinuation {
            AppLog.recorderUI.atNotice.notice("prepareToRecord: a mic choice was already pending; resolving it to the default before starting a new one")
            stale.resume(returning: nil)
        }
        micChoiceContinuation = continuation
    }

    #if DEBUG
    /// Test-only: whether a mic-choice continuation is currently pending,
    /// so a test can poll for it to actually be stored before simulating a
    /// second concurrent request, instead of guessing a fixed delay.
    var hasPendingMicChoiceContinuationForTesting: Bool { micChoiceContinuation != nil }
    #endif

    func prepareCaptureOwnership() throws -> Recording {
        guard meeting.modelContext === modelContext else {
            throw AppError.persistenceFailed(NSLocalizedString(
                "recorder.meeting_unavailable",
                comment: "The meeting is unavailable in the active store"
            ))
        }
        let recordingID = UUID()
        let recording = Recording(
            id: recordingID,
            meeting: meeting,
            fileName: AudioFileStore.fileName(meetingID: meeting.id, recordingID: recordingID),
            duration: 0,
            transcriptionMode: defaultMode,
            captureState: .preparing
        )
        modelContext.insert(recording)
        do {
            try lifecycleSaver.save(modelContext)
            activeRecording = recording
            return recording
        } catch {
            modelContext.delete(recording)
            throw AppError.persistenceFailed(error.localizedDescription)
        }
    }

    private func prepareCaptureOwnershipOrPresentError() -> Recording? {
        do {
            return try prepareCaptureOwnership()
        } catch let appError as AppError {
            error = appError
        } catch {
            self.error = .persistenceFailed(error.localizedDescription)
        }
        return nil
    }

    private func canBeginCapture() async -> Bool {
        guard activeRecording == nil else {
            error = .audioError(NSLocalizedString(
                "recorder.already_active",
                comment: "A recording is already starting or active"
            ))
            return false
        }
        AppLog.recorderUI.atNotice.notice("startRecording: begin, requesting permission")
        guard await recorder.requestMicrophonePermission() else {
            AppLog.recorderUI.atError.error("startRecording: permission denied")
            permissionDenied = true
            return false
        }
        return true
    }

    /// Request permission (if needed) and begin recording.
    func startRecording() async {
        guard await canBeginCapture() else { return }
        cancellationRequested = false
        isStarting = true
        defer { isStarting = false }
        guard let recording = prepareCaptureOwnershipOrPresentError() else { return }
        let fileName = recording.fileName
        companions.begin(recordingID: recording.id, language: meeting.language)
        do {
            try await recorder.start(fileName: fileName)
            recording.captureState = .recording
            do {
                try lifecycleSaver.save(modelContext)
            } catch {
                let result = recorder.stop()
                finalizeCapture(recording, result: result, forcedReason: .interruptedDuringCapture)
                throw AppError.persistenceFailed(error.localizedDescription)
            }
            lockScreenController.start(
                title: displayTitle,
                state: recorder.state,
                elapsed: recorder.elapsed,
                highlightCount: 0
            )
            RecordingCommandRouter.shared.register(
                onTogglePause: { [weak self] in self?.togglePause() },
                onPause: { [weak self] in
                    AppLog.recorderUI.atNotice.notice("onPause: Watch-issued pause invoked directly")
                    self?.recorder.pause(reason: .watchCommand)
                },
                onResume: { [weak self] in _ = self?.recorder.resume() },
                onStop: { [weak self] in self?.stopAndSave() ?? false },
                onHighlight: { [weak self] in self?.markHighlight() },
                activityState: { [weak self] in
                    guard let self else { return nil }
                    return RecordingSurfacePayloads.activityState(
                        for: self.recorder.state,
                        elapsed: self.recorder.elapsed,
                        highlightCount: self.recorder.highlights.count
                    )
                }
            )
            // Non-blocking: request notification authorization only after capture is running.
            notificationCoordinator.requestPermissionIfNeeded(isEnabled: notifyOnRecordingInterruption)
            await companions.awaitLiveStart()
            AppLog.recorderUI.atInfo.info("startRecording: done, state=\(String(describing: self.recorder.state), privacy: .public)")
        } catch let appError as AppError {
            if cancellationRequested { return }
            // H9 PR 22, item 5: `logCode` is content-free; `errorDescription`
            // can interpolate a raw underlying error's own
            // `localizedDescription` for several `AppError` cases, which
            // must not reach a `.public` log line unredacted.
            AppLog.recorderUI.atError.error("startRecording: AppError code=\(appError.logCode, privacy: .public) detail=\(appError.privateContext ?? "", privacy: .private)")
            recoverFailedStart(recording)
            await companions.finishAfterFailedStart()
            if error == nil { error = appError }
        } catch is CancellationError {
            if !cancellationRequested { recoverFailedStart(recording) }
            await companions.finishAfterFailedStart()
        } catch {
            if cancellationRequested { return }
            AppLog.recorderUI.atError.error("startRecording: error code=\(error.publicLogCode, privacy: .public) detail=\(error.localizedDescription, privacy: .private)")
            recoverFailedStart(recording)
            await companions.finishAfterFailedStart()
            if self.error == nil { self.error = .audioError(error.localizedDescription) }
        }
    }

    func markHighlight() {
        recorder.markHighlight()
    }

    /// Write `jpegData` to protected storage and register it against the
    /// active recording's timeline. Returns `false` (and discards the file)
    /// when there is no active recording to attach it to — e.g. the sheet
    /// stayed open across a stop/pause race.
    func capturePhoto(jpegData: Data) -> Bool {
        guard let recording = activeRecording else { return false }
        do {
            let fileName = try photoWriter(jpegData, recording.id)
            guard recorder.registerPhoto(fileName: fileName) != nil else {
                photoDeleter(fileName)
                return false
            }
            return true
        } catch {
            AppLog.recorderUI.atError.error(
                "capturePhoto: write failed code=\(error.publicLogCode, privacy: .public)"
            )
            return false
        }
    }

    /// On-device OCR (Vision) over a just-captured photo, best-effort and
    /// off-main. Never fails the capture itself — a failure just leaves
    /// `recognizedText` nil, same as a photo with no legible text.
    private func recognizePhotoText(_ photo: MeetingPhoto) {
        let photoID = photo.id
        let url = photo.fileURL
        Task { [modelContext, container = modelContext.container] in
            // OCR may finish after the recorder and its store owner have gone away.
            defer { withExtendedLifetime(container) {} }
            let operationID = OperationID()
            do {
                let text = try await withResourceReservation(.photoTextRecognition) {
                    await Task.detached(priority: .utility) {
                        await PhotoTextRecognizer.recognizeText(at: url)
                    }.value
                }
                let descriptor = FetchDescriptor<MeetingPhoto>(predicate: #Predicate { $0.id == photoID })
                if let row = try? modelContext.fetch(descriptor).first {
                    row.recognizedText = text
                    if let saveFailure = modelContext.saveOrError() {
                        throw saveFailure
                    }
                }
                ReliabilityLog.record(ReliabilityEvent(
                    operationID: operationID,
                    operation: "photo_ocr",
                    outcome: .succeeded
                ))
            } catch {
                ReliabilityLog.record(ReliabilityEvent(
                    operationID: operationID,
                    operation: "photo_ocr",
                    outcome: .failed,
                    code: error.publicLogCode
                ))
            }
        }
    }

    func togglePause() {
        AppLog.recorderUI.atInfo.info("togglePause: state=\(String(describing: self.recorder.state), privacy: .public)")
        switch recorder.state {
        case .recording: recorder.pause(reason: .userToggle)
        case .paused: recorder.resume()
        case .idle: break
        }
    }

    /// Stop, save the segment to SwiftData, and flag completion. Returns
    /// whether the recording was durably finalized to disk — `false` for a
    /// recovery-needed outcome or a persistence failure, `true` otherwise
    /// (including "no active recording", a legitimate no-op). Consumed by
    /// `RecordingCommandRouter`'s Watch command reply (H8 PR 20), since this
    /// method already runs entirely synchronously, finalization included, so
    /// the outcome is known before it returns rather than discovered later.
    @discardableResult
    func stopAndSave() -> Bool {
        AppLog.recorderUI.atNotice.notice("stopAndSave: called state=\(String(describing: self.recorder.state), privacy: .public)")
        let end = recorder.elapsed
        guard let recording = activeRecording else {
            companions.stopLiveOnly(at: end)
            finishExternalRecordingState()
            return true
        }
        recording.captureState = .finalizing
        do {
            try lifecycleSaver.save(modelContext)
        } catch {
            AppLog.persistence.atError.error("recording: finalizing transition save failed")
        }
        let result = recorder.stop()
        let finalized = finalizeCapture(recording, result: result)
        companions.finish(at: end)
        finishExternalRecordingState()
        return finalized
    }

    @discardableResult
    func finalizeCapture(
        _ recording: Recording,
        result: AudioRecordingResult?,
        forcedReason: CaptureRecoveryReason? = nil
    ) -> Bool {
        let recoveryReason = forcedReason ?? result?.captureFailure.map(CaptureRecoveryReason.init)
        do {
            let metadata = try fileFinalizer.finalize(fileName: recording.fileName)
            if metadata.duration < 0.5, recoveryReason == nil {
                return discardShortRecording(recording, result: result)
            }
            recording.duration = metadata.duration
            recording.fileSize = metadata.fileSize
            recording.captureState = recoveryReason == nil ? .ready : .recoveryNeeded
            recording.captureRecoveryReason = recoveryReason
        } catch let finalizationError as RecordingFileFinalizationError {
            recording.captureState = .recoveryNeeded
            recording.captureRecoveryReason = recoveryReason ?? finalizationError.recoveryReason
        } catch {
            recording.captureState = .recoveryNeeded
            recording.captureRecoveryReason = recoveryReason ?? .unreadableFile
        }
        // A locked phone can close the recording but not reopen it yet.
        // The timeline already belongs to this take, even if the file needs recovery.
        if let result {
            recording.highlights = result.highlights
            for capturedPhoto in result.photos {
                let photo = MeetingPhoto(
                    id: capturedPhoto.id,
                    recording: recording,
                    fileName: capturedPhoto.fileName,
                    capturedAt: capturedPhoto.capturedAt,
                    createdAt: capturedPhoto.createdAt
                )
                modelContext.insert(photo)
                recognizePhotoText(photo)
            }
        }
        CaptureReliability.finalized(fileName: recording.fileName, reason: recording.captureRecoveryReason)

        do {
            try lifecycleSaver.save(modelContext)
            if recording.fileSize > 0 { onRecordingSaved() }
            activeRecording = nil
        } catch {
            self.error = .persistenceFailed(error.localizedDescription)
            return false
        }
        if recording.captureState == .ready {
            didSaveRecording = true
            return true
        } else {
            finishAfterErrorDismissal = true
            error = .audioError(NSLocalizedString(
                "recorder.partial_saved",
                comment: "A partial recording was preserved after a capture failure"
            ))
            return false
        }
    }

    @discardableResult
    private func discardShortRecording(_ recording: Recording, result: AudioRecordingResult?) -> Bool {
        companions.discard()
        AudioFileStore.delete(fileName: recording.fileName)
        for capturedPhoto in result?.photos ?? [] {
            PhotoFileStore.delete(fileName: capturedPhoto.fileName)
        }
        MeetingLibrary.deleteRecordingRows(recording, in: modelContext)
        do {
            try lifecycleSaver.save(modelContext)
            activeRecording = nil
            didSaveRecording = true
            return true
        } catch {
            self.error = .persistenceFailed(error.localizedDescription)
            return false
        }
    }

    private func recoverFailedStart(_ recording: Recording) {
        guard recording.captureState == .preparing || recording.captureState == .recording else { return }
        if AudioFileStore.byteSize(fileName: recording.fileName) == 0 {
            companions.discard()
            AudioFileStore.delete(fileName: recording.fileName)
            MeetingLibrary.deleteRecordingRows(recording, in: modelContext)
            do {
                try lifecycleSaver.save(modelContext)
                activeRecording = nil
            } catch {
                self.error = .persistenceFailed(error.localizedDescription)
            }
            return
        }
        finalizeCapture(recording, result: nil, forcedReason: .interruptedBeforeStart)
    }

    func handleSceneDidEnterBackground() {
        paperNotes.flushForBackground()
        // Re-run the decision: a pause that began in the foreground may now need the Live Activity alert.
        if hasInvoluntaryPause { interruptionBegan(isInBackground: true) }
    }

    private func interruptionBegan(isInBackground: Bool? = nil) {
        notificationCoordinator.interruptionBegan(
            isEnabledInSettings: notifyOnRecordingInterruption,
            isInBackground: isInBackground ?? self.isInBackground()
        ) { [weak self] in
            guard let self else { return }
            if let override = self.alertLiveActivityOverride { override() } else { self.lockScreenController.alertInterruption() }
        }
    }

    private func finishExternalRecordingState() {
        lockScreenController.end()
        RecordingCommandRouter.shared.unregister()
        PhoneSessionController.shared.notifyEnded()
        notificationCoordinator.interruptionEnded()
    }

    func dismissError() {
        error = nil
        guard finishAfterErrorDismissal else { return }
        finishAfterErrorDismissal = false
        didSaveRecording = true
    }

    func cancel() {
        cancellationRequested = true
        companions.cancel(at: recorder.elapsed)
        recorder.cancel()
        if let recording = activeRecording {
            MeetingLibrary.deleteRecordingRows(recording, in: modelContext)
            do {
                try lifecycleSaver.save(modelContext)
                activeRecording = nil
            } catch {
                self.error = .persistenceFailed(error.localizedDescription)
            }
        }
        finishExternalRecordingState()
    }
}
