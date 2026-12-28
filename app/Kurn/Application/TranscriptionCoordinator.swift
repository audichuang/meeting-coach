//
//  TranscriptionCoordinator.swift
//  Kurn
//
//  Owns every transcription run for the process: starting, pausing, stopping
//  and resuming it, persisting what the pipeline produced, reconciling the
//  meeting's speakers, and the best-effort enrichment that follows (AI title,
//  semantic index, wiki). Heavy work runs in the value-type services off the
//  main actor; all model mutation happens here on the main actor.
//
//  It used to be `TranscriptionViewModel`, which also generated and translated
//  summaries, and the `BGProcessingTask` runner depended on it — a lower layer
//  reaching up into a view model to transcribe. Transcription has no screen of
//  its own to serve: the scene and the background window drive the same runs,
//  so it lives in Application/ and `TranscriptionScheduler` depends on it
//  directly. Summary generation, which only the meeting screen starts, stayed
//  behind as `SummaryViewModel`. Its state is still `@Observable` because the
//  meeting screen renders per-recording progress straight from it.
//

import Foundation
import KurnCore
import Observation
import SwiftData

@MainActor
@Observable
final class TranscriptionCoordinator {
    /// An ordered update emitted by the transcription pipeline's `@Sendable`
    /// callbacks and applied on the main actor in emission order (see
    /// `transcribe(_:route:)`). Checkpoints are deliberately not
    /// routed through this channel (see `onCheckpoint` below, H4): a
    /// checkpoint must be durably saved — and its save failure must stop the
    /// pipeline — before the next chunk starts, which a fire-and-forget
    /// `continuation.yield` cannot do.
    private enum PipelineEvent: Sendable {
        case phase(TranscriptionPhase)
        case diarizationWarning(String)
    }

    /// IDs of recordings currently transcribing, for per-row spinners.
    private(set) var transcribingIDs: Set<UUID> = []
    /// Active pipeline phase per recording, so the UI can show the current stage.
    private(set) var phases: [UUID: TranscriptionPhase] = [:]
    /// Best-effort work still running after a transcript has already been saved.
    /// Kept separate from `phases` so the recording can honestly show `.done`
    /// instead of holding the transcription bar at "Finalizing".
    var postTranscriptionPhases: [UUID: PostTranscriptionPhase] = [:]
    /// Failures not tied to any one recording — a generic `persist()` save
    /// (which commits whatever is pending across the whole context, not one
    /// recording's own changes) or an explicit AI title regeneration.
    var error: AppError?
    /// Transcription failures, keyed by recording (H9 PR 21) — split out of
    /// the single `error` above because `TranscriptionCoordinator` is one
    /// app-wide shared instance (`KurnApp`, injected via `.environment`, read
    /// by every `MeetingDetailView` through `@Environment`), so two different
    /// recordings transcribing concurrently used to be able to clobber or
    /// misattribute each other's failure through that one shared property —
    /// exactly `diarizationWarnings`' own problem below, generalized to
    /// blocking transcription errors. `MeetingDetailView` binds its
    /// `.errorAlert` to `transcriptionError(for:)`/`clearTranscriptionError(for:)`
    /// for the recording it's actually showing.
    private(set) var errorsByRecording: [UUID: AppError] = [:]
    /// Non-fatal diarization failures (e.g. a FluidAudio model download error),
    /// keyed by recording so concurrent transcriptions of different recordings
    /// never clobber or misattribute each other's warning. Transcription still
    /// succeeds; this is a banner, not an `AppError`.
    private(set) var diarizationWarnings: [UUID: String] = [:]
    /// A voiceprint match for a new `Speaker` row, found in a different
    /// meeting — staged, never silently applied. See
    /// `TranscriptionCoordinator+CrossMeetingSpeakerMatch.swift`.
    var pendingCrossMeetingMatches: [CrossMeetingSpeakerMatch] = []
    /// Recordings whose correction stage is currently being retried in
    /// isolation (H5 PR 13). Not `private(set)` —
    /// `TranscriptionCoordinator+CorrectionRetry.swift` needs to mutate it.
    var correctionTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var isErasingLibrary = false

    func isRetryingCorrection(_ recording: Recording) -> Bool {
        correctionTasks[recording.id] != nil
    }

    /// Task handles for transcriptions started via `startTranscription`, so
    /// they can be cancelled (by the user or by the background window expiring).
    var transcriptionTasks: [UUID: Task<Void, Never>] = [:]
    /// Post-transcription work is intentionally unstructured relative to the
    /// transcription task: pausing/stopping the audio pipeline no longer applies
    /// after its transcript has been persisted.
    var postTranscriptionTasks: [UUID: Task<Void, Never>] = [:]
    /// Identity guard preventing a cancelled task's deferred cleanup from
    /// clearing a newer task registered for the same recording.
    private var postTranscriptionRunIDs: [UUID: UUID] = [:]
    /// Meeting associated with each post-processing task. Starting another
    /// transcription for the same meeting cancels stale work based on the old
    /// transcript, even when it belongs to a different recording.
    var postTranscriptionMeetingIDs: [UUID: UUID] = [:]
    /// Recordings being fully stopped (not just paused): on cancellation their
    /// checkpoint is cleared and status resets to `.none` instead of `.pending`.
    private var stoppingIDs: Set<UUID> = []
    /// Recordings for which a cancel/stop was requested but the cooperative task
    /// cancellation hasn't propagated yet. The UI uses this for immediate feedback.
    var cancellingIDs: Set<UUID> = []
    /// Recordings this instance is transcribing, so `@Sendable` pipeline
    /// callbacks can reach the model by ID after hopping to the main actor.
    /// Not `private` — `TranscriptionCoordinator+ResumeBudget.swift` needs it.
    var activeRecordings: [UUID: Recording] = [:]
    /// Owning meeting ID for each in-flight recording, captured up front so
    /// deleting a meeting cancels its running transcriptions even after relationships clear.
    var activeRecordingMeetingIDs: [UUID: UUID] = [:]
    /// Recordings this instance is actually working on. The foreground
    /// recovery sweep uses this to distinguish a live run (leave alone) from a
    /// stale persisted `.inProgress` (reset to resumable). There is one
    /// instance per process — `KurnApp`'s `AppComposition` hands the same one
    /// to the scene and to the `BGProcessingTask` runner — so this per-instance
    /// set is also what keeps a recording from transcribing twice at once.
    var activeTranscriptionIDs: Set<UUID> { transcribingIDs }

    /// Not `private` — `TranscriptionCoordinator+CrossMeetingSpeakerMatch.swift`
    /// and `TranscriptionCoordinator+Speakers.swift` need it.
    let modelContext: ModelContext
    /// Not `private` — `TranscriptionCoordinator+CorrectionRetry.swift` needs
    /// it to retry just the correction stage without repeating the rest of
    /// the pipeline.
    let transcriptionService: TranscriptionService
    private let configuration: () -> PipelineConfiguration
    private let prepareAudio: @MainActor (Recording) async throws -> Void
    /// Not `private` — `TranscriptionCoordinator+AITitle.swift` needs it.
    let aiTitleCoordinator: AITitleCoordinator
    /// App-wide settings, injected at construction by `AppComposition` so
    /// usage stats and title generation never run against a missing value.
    /// `nil` only in tests that exercise the pipeline without preferences.
    let appSettings: AppSettings?
    /// App-wide semantic-index coordinator. A finished transcription updates
    /// the meeting's on-device index through it. `nil` only in tests.
    let semanticIndexCoordinator: SemanticIndexCoordinator?
    /// App-wide wiki coordinator. A finished transcription refreshes the
    /// meeting's condensed wiki article through it (opt-in). `nil` only in tests.
    let wikiCoordinator: WikiCoordinator?
    /// Told about each finished transcript, to time the App Store rating
    /// request. `nil` only in tests.
    let reviewPrompt: ReviewPromptCoordinator?
    /// Invoked after a coach recording commits a non-empty formal transcript,
    /// including when that happens later via resume or retry.
    let onCoachTranscriptCommitted: (@MainActor (Meeting, Recording) -> Void)?

    init(
        modelContext: ModelContext,
        appSettings: AppSettings? = nil,
        semanticIndexCoordinator: SemanticIndexCoordinator? = nil,
        wikiCoordinator: WikiCoordinator? = nil,
        reviewPrompt: ReviewPromptCoordinator? = nil,
        aiTitleCoordinator: AITitleCoordinator = AITitleCoordinator(),
        transcriptionService: TranscriptionService = TranscriptionService(),
        configuration: (() -> PipelineConfiguration)? = nil,
        prepareAudio: @escaping @MainActor (Recording) async throws -> Void = { _ in },
        onCoachTranscriptCommitted: (@MainActor (Meeting, Recording) -> Void)? = nil
    ) {
        self.modelContext = modelContext
        self.appSettings = appSettings
        self.semanticIndexCoordinator = semanticIndexCoordinator
        self.wikiCoordinator = wikiCoordinator
        self.reviewPrompt = reviewPrompt
        self.aiTitleCoordinator = aiTitleCoordinator
        self.transcriptionService = transcriptionService
        self.configuration = configuration ?? { appSettings?.pipelineConfiguration ?? PipelineConfiguration() }
        self.prepareAudio = prepareAudio
        self.onCoachTranscriptCommitted = onCoachTranscriptCommitted
    }

    /// Persist pending model changes, surfacing failures instead of dropping
    /// them silently — a failed save otherwise leaves the in-memory models and
    /// the store diverged (e.g. status shown as `.done` but stored as `.inProgress`).
    func persist() {
        do {
            try modelContext.save()
        } catch {
            self.error = .persistenceFailed(error.localizedDescription)
        }
    }

    /// The transcription failure attributed to this recording, if any (H9 PR
    /// 21) — distinct from `error` so two different recordings' concurrent
    /// transcription failures can't clobber or misattribute each other.
    func transcriptionError(for recording: Recording) -> AppError? {
        errorsByRecording[recording.id]
    }

    func clearTranscriptionError(for recording: Recording) {
        errorsByRecording[recording.id] = nil
    }

    #if DEBUG
    /// Test-only: `transcribe()`'s real failure paths need the full pipeline
    /// running, so `KurnTests` sets `errorsByRecording` directly instead
    /// (see `TranscriptionCoordinatorErrorAttributionTests`) rather than
    /// widening the real API with a public setter.
    func setTranscriptionErrorForTesting(_ error: AppError, for recording: Recording) {
        errorsByRecording[recording.id] = error
    }
    #endif

    func isTranscribing(_ recording: Recording) -> Bool {
        transcribingIDs.contains(recording.id)
    }

    func isCancelling(_ recording: Recording) -> Bool {
        cancellingIDs.contains(recording.id)
    }

    /// The pipeline stage currently running for a recording, if any.
    func phase(for recording: Recording) -> TranscriptionPhase? {
        phases[recording.id]
    }

    func postTranscriptionPhase(for recording: Recording) -> PostTranscriptionPhase? {
        postTranscriptionPhases[recording.id]
    }

    // MARK: - Transcription

    /// Request the on-device Speech permission. Only the Apple Speech engine
    /// needs it; the FluidAudio and Whisper engines don't use `SFSpeechRecognizer`.
    func ensureSpeechAuthorization() async -> Bool {
        await OnDeviceTranscriber().requestAuthorization()
    }

    enum Trigger { case manual, automatic }

    struct Route {
        let language: MeetingLanguage
        let config: PipelineConfiguration
        let isCoach: Bool

        var canRunInBackground: Bool { !TranscriptionScheduler.pipelineUsesCoreML(config) }

        var requiresNetwork: Bool {
            config.transcription == .whisperAPI ||
                (config.effectiveCorrection == .llm && config.correctionProvider.kind != .appleOnDevice)
        }
    }

    func route(for recording: Recording) -> Route {
        let base = configuration()
        let coach = isCoachRecording(recording)
        return Route(
            language: coach ? .chinese : recording.meeting?.language ?? .autoDetect,
            config: coach ? base.forMeetingCoach : base,
            isCoach: coach
        )
    }

    /// Whether `recording` was made with the meeting coach, so every start,
    /// retry, re-transcription, and resume uses the coach pipeline.
    private func isCoachRecording(_ recording: Recording) -> Bool {
        let recordingID = recording.id
        var descriptor = FetchDescriptor<CoachRecord>(predicate: #Predicate { $0.recordingID == recordingID })
        descriptor.fetchLimit = 1
        if let records = try? modelContext.fetch(descriptor), !records.isEmpty {
            return true
        }
        return recording.meeting?.coachRecords.contains { $0.recordingID == recordingID } ?? false
    }

    @discardableResult
    func startTranscription(_ recording: Recording, trigger: Trigger) -> Task<Void, Never>? {
        start(recording, route: route(for: recording), trigger: trigger)
    }

    private func start(_ recording: Recording, route: Route, trigger: Trigger) -> Task<Void, Never>? {
        guard !isErasingLibrary else { return nil }
        if trigger == .automatic, recording.transcriptionStatus == .pending, !admitAutomaticResume(recording) { return nil }
        guard recording.isReadyForConsumption else { return nil }
        let recordingID = recording.id
        guard transcriptionTasks[recordingID] == nil,
              !transcribingIDs.contains(recordingID) else {
            AppLog.transcription.atInfo.info("VM: start ignored, already in flight id=\(recordingID, privacy: .public)")
            return nil
        }
        if trigger == .manual { recording.automaticResumeAttempts = 0 }
        clearTranscriptionError(for: recording)
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                self.transcriptionTasks[recordingID] = nil
                self.cancellingIDs.remove(recordingID)
                self.stoppingIDs.remove(recordingID)
            }
            guard !Task.isCancelled else { return }
            await self.transcribe(recording, route: route)
        }
        transcriptionTasks[recordingID] = task
        return task
    }

    /// Cancel an in-flight transcription started via `startTranscription`.
    /// Progress up to the last completed chunk stays in the checkpoint and the
    /// recording is left `.pending`, so a later run resumes rather than restarts.
    func cancelTranscription(_ recording: Recording) {
        let recordingID = recording.id
        AppLog.transcription.atNotice.notice("VM: pause requested id=\(recordingID, privacy: .public) phase=\(self.phases[recordingID]?.displayName ?? "unknown", privacy: .public) taskFound=\(self.transcriptionTasks[recordingID] != nil, privacy: .public)")
        cancellingIDs.insert(recording.id)
        transcriptionTasks[recording.id]?.cancel()
    }

    /// Fully stop an in-flight transcription: cancels the task, clears any saved
    /// checkpoint, and resets status to `.none` so the user must start fresh.
    func stopTranscription(_ recording: Recording) {
        let recordingID = recording.id
        AppLog.transcription.atNotice.notice("VM: stop requested id=\(recordingID, privacy: .public) phase=\(self.phases[recordingID]?.displayName ?? "unknown", privacy: .public) taskFound=\(self.transcriptionTasks[recordingID] != nil, privacy: .public)")
        cancellingIDs.insert(recording.id)
        stoppingIDs.insert(recording.id)
        transcriptionTasks[recording.id]?.cancel()
    }

    /// Cancel every in-flight transcription started via `startTranscription`.
    /// A background window cancels only the tasks it resumed.
    func cancelAllTranscriptions() {
        for task in transcriptionTasks.values {
            task.cancel()
        }
    }

    /// Wait until every transcription task started via `startTranscription`
    /// has finished (each removes itself from the registry as it completes).
    func awaitActiveTranscriptions() async {
        while let entry = transcriptionTasks.first {
            await entry.value.value
            transcriptionTasks[entry.key] = nil
        }
    }

    private func transcribe(_ recording: Recording, route: Route) async {
        guard recording.isReadyForConsumption,
              !transcribingIDs.contains(recording.id) else { return }

        let recordingID = recording.id
        // H9 PR 22, item 5: one id correlates every `ReliabilityEvent` this
        // attempt produces (started through its terminal outcome), the same
        // "operation run" grouping `DocumentGenerationViewModel` already
        // established for its own operation.
        let runID = OperationID()
        let startedAt = Date()
        AppLog.transcription.atNotice.notice("VM: transcribe requested id=\(recordingID, privacy: .public) engine=\(route.config.transcription.rawValue, privacy: .public)")
        ReliabilityLog.record(ReliabilityEvent(operationID: runID, operation: "transcription", outcome: .started))

        transcribingIDs.insert(recordingID)
        activeRecordings[recordingID] = recording
        if let meetingID = recording.meeting?.id {
            activeRecordingMeetingIDs[recordingID] = meetingID
        }
        phases[recordingID] = .preparing
        defer {
            transcribingIDs.remove(recordingID)
            activeRecordings[recordingID] = nil
            activeRecordingMeetingIDs[recordingID] = nil
            phases[recordingID] = nil
        }
        // Capture primitives before suspending.
        let fileName = recording.fileName
        var didStartTranscription = false

        // Progress persisted by an earlier interrupted run; the pipeline skips
        // already-transcribed chunks when it still matches. A checkpoint that
        // fails to decode or verify starts this run from the beginning, but
        // the discard is explicit and logged, never a lenient decode's nil.
        let checkpointOutcome = recording.transcriptionCheckpointOutcome
        if checkpointOutcome.isUnreadable {
            AppLog.transcription.atError.error("VM: checkpoint corrupted id=\(recordingID, privacy: .public), starting over")
        }
        let checkpoint = checkpointOutcome.decodedValue
        if let checkpoint {
            AppLog.transcription.atNotice.notice("VM: checkpoint found id=\(recordingID, privacy: .public) engine=\(checkpoint.engineRaw, privacy: .public) lang=\(checkpoint.languageRaw, privacy: .public) compacted=\(checkpoint.compacted, privacy: .public) chunks=\(checkpoint.completedChunks, privacy: .public)/\(checkpoint.totalChunks, privacy: .public) spans=\(checkpoint.spans.count, privacy: .public)")
        }
        // Baseline for the automatic-resume budget (H4): captured once, before
        // this attempt does anything, so "did this attempt make progress" is
        // judged against where it *started* — not against whatever happens to
        // be currently stored. That distinction matters when the pipeline
        // configuration changed since the last attempt: a mismatched
        // fingerprint restarts the chunk plan from zero, so the freshly
        // restarted run's own first saved chunk must still count as progress
        // even though its `completedChunks` (1) is lower than the abandoned
        // old run's (which could be much higher).
        let completedChunksAtAttemptStart = checkpoint?.completedChunks ?? 0

        // Long transcriptions (especially the chunked Whisper path) would
        // otherwise be aborted when the app is backgrounded and the system
        // suspends it. Hold a background-task assertion for the duration so the
        // work gets a finite grace window; when the system reclaims it, cancel
        // the run so it checkpoints as `.pending` (resumed on next foreground)
        // instead of freezing mid-chunk.
        let background = BackgroundActivity()
        background.begin(name: "ai.kurn.transcription") { [weak self] in
            AppLog.transcription.atNotice.notice("VM: background task expired, cancelling id=\(recordingID, privacy: .public)")
            self?.transcriptionTasks[recordingID]?.cancel()
        }
        defer { background.end() }

        // Phase/warning callbacks fire off the main actor. Route them through a
        // single ordered channel (rather than spawning an independent
        // `Task { @MainActor }` per callback, which has no ordering guarantee)
        // so they apply in emission order and are fully drained before the
        // completion/error path mutates the recording. Checkpoints skip this
        // channel entirely (see `onCheckpoint` below): they are awaited and
        // saved synchronously inline with the pipeline, so by the time
        // `transcribe` returns every checkpoint save has already completed —
        // there is no "enqueued but not yet applied" checkpoint state left to
        // race against `saveTranscript`/the stop path clearing it.
        let (events, continuation) = AsyncStream<PipelineEvent>.makeStream()
        let consumer = Task { @MainActor [weak self] in
            for await event in events {
                guard let self else { continue }
                switch event {
                case .phase(let phase): self.phases[recordingID] = phase
                case .diarizationWarning(let message): self.diarizationWarnings[recordingID] = message
                }
            }
        }
        // `finish()` is idempotent; the explicit `drainEvents()` calls close the
        // stream first, this is only a safety net for any future exit path.
        defer { continuation.finish() }

        // Close the channel and wait for the consumer to apply every pending
        // event before touching completion/error state. Call this first in the
        // success path and in every `catch`, ahead of any recording mutation.
        func drainEvents() async {
            continuation.finish()
            await consumer.value
        }

        do {
            try Task.checkCancellation()
            try await prepareAudio(recording)
            try Task.checkCancellation()
            guard let preparedRecording = existingRecording(id: recordingID) else { throw CancellationError() }
            // Downloading is preflight, not a transcription run. A deferred
            // download must not overwrite the previously synced transcript status.
            cancelPostTranscriptionWork(for: preparedRecording.meeting?.id)
            preparedRecording.transcriptionStatus = .inProgress
            preparedRecording.transcriptionMode = route.config.transcription.storageMode
            diarizationWarnings[recordingID] = nil
            persist()
            didStartTranscription = true
            // Only Apple Speech needs speech authorization; do not prompt until audio is available.
            if route.config.transcription == .appleSpeech, !(await ensureSpeechAuthorization()) {
                throw AppError.permissionDenied(NSLocalizedString("error.speech_permission", comment: "Speech permission"))
            }
            let output = try await transcriptionService.transcribe(
                fileURL: AudioFileStore.resolveURL(fileName: fileName),
                fileName: fileName,
                language: route.language,
                config: route.config,
                checkpoint: checkpoint,
                onPhase: { continuation.yield(.phase($0)) },
                onDiarizationWarning: { continuation.yield(.diarizationWarning($0)) },
                onCheckpoint: { [weak self] checkpoint in
                    try await self?.storeCheckpointDurably(
                        checkpoint,
                        for: recordingID,
                        completedChunksAtAttemptStart: completedChunksAtAttemptStart
                    )
                }
            )
            await drainEvents()
            try Task.checkCancellation()
            guard let liveRecording = existingRecording(id: recordingID) else {
                throw CancellationError()
            }

            let committed = try saveTranscript(output, for: liveRecording)
            AppLog.transcription.atNotice.notice("VM: transcribe succeeded id=\(recordingID, privacy: .public) segments=\(output.segments.count, privacy: .public)")
            ReliabilityLog.record(ReliabilityEvent(
                operationID: runID, operation: "transcription", outcome: .succeeded,
                elapsedSeconds: Date().timeIntervalSince(startedAt)
            ))
            appSettings?.recordTranscriptionEngineUsed(route.config.transcription)
            reviewPrompt?.noteSuccessfulMoment()
            if let settings = appSettings {
                startPostTranscriptionWork(for: liveRecording, settings: settings)
            }
            if committed, route.isCoach, !output.segments.isEmpty, let meeting = liveRecording.meeting, !meeting.isDeleted {
                onCoachTranscriptCommitted?(meeting, liveRecording)
            }
        } catch {
            await drainEvents()
            guard !isErasingLibrary else { return }
            let appError = error as? AppError ?? .transcriptionFailed(error.localizedDescription)
            if error is CancellationError || Self.isResumableCancellation(appError) {
                ReliabilityLog.record(ReliabilityEvent(
                    operationID: runID, operation: "transcription", outcome: .cancelled,
                    elapsedSeconds: Date().timeIntervalSince(startedAt)
                ))
                finishCancelled(id: recordingID, didStart: didStartTranscription)
            } else {
                guard let liveRecording = existingRecording(id: recordingID) else {
                    stoppingIDs.remove(recordingID)
                    return
                }
                // Failed — but the checkpoint is kept, so a manual retry
                // resumes from the last completed chunk.
                if didStartTranscription {
                    liveRecording.transcriptionStatus = .failed
                    persist()
                }
                errorsByRecording[recordingID] = appError
                let context = Self.logContext(for: appError)
                // H9 PR 22, item 5: log the content-free `logCode`, never
                // `errorDescription` — several `AppError` cases interpolate a
                // raw underlying error's own `localizedDescription` into
                // their safe user-facing text, which would otherwise reach
                // this `.public` line unredacted. The detail stays available
                // at `.private` for a developer with Console access and the
                // private-data profile, never in the default log stream.
                AppLog.transcription.atError.error("VM: transcribe failed (AppError) id=\(recordingID, privacy: .public) context=\(context, privacy: .public) code=\(appError.logCode, privacy: .public) detail=\(appError.privateContext ?? "", privacy: .private)")
                ReliabilityLog.record(ReliabilityEvent(
                    operationID: runID, operation: "transcription", outcome: .failed,
                    elapsedSeconds: Date().timeIntervalSince(startedAt), code: appError.logCode
                ))
            }
        }
    }

    /// Continue optional enrichment after the authoritative transcript has been
    /// persisted and the transcription task has returned to the UI. Each step is
    /// best-effort and exposes its own state; failures never mutate transcription
    /// status and do not prevent later steps from being attempted.
    private func startPostTranscriptionWork(for recording: Recording, settings: AppSettings) {
        guard let meeting = recording.meeting else { return }
        let recordingID = recording.id
        let meetingID = meeting.id
        let runID = UUID()

        postTranscriptionTasks[recordingID]?.cancel()
        postTranscriptionMeetingIDs[recordingID] = meetingID
        postTranscriptionRunIDs[recordingID] = runID
        postTranscriptionTasks[recordingID] = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.postTranscriptionRunIDs[recordingID] == runID {
                    self.postTranscriptionPhases[recordingID] = nil
                    self.postTranscriptionTasks[recordingID] = nil
                    self.postTranscriptionMeetingIDs[recordingID] = nil
                    self.postTranscriptionRunIDs[recordingID] = nil
                }
            }

            guard !Task.isCancelled else { return }
            if self.shouldGenerateAITitle(for: meeting, settings: settings) {
                self.postTranscriptionPhases[recordingID] = .generatingTitle
                await self.generateAITitle(for: meeting, settings: settings)
            }
            guard !Task.isCancelled, self.existingRecording(id: recordingID) != nil else { return }

            if settings.semanticSearchEnabled, let semanticIndexCoordinator = self.semanticIndexCoordinator {
                self.postTranscriptionPhases[recordingID] = .indexing
                await semanticIndexCoordinator.index(meeting)
            }
            guard !Task.isCancelled, self.existingRecording(id: recordingID) != nil else { return }

            if self.shouldGenerateWiki(settings: settings),
               let wikiCoordinator = self.wikiCoordinator {
                self.postTranscriptionPhases[recordingID] = .generatingWiki
                await wikiCoordinator.generate(meeting)
            }
        }
    }

    /// Stop enrichment based on a now-stale transcript before re-transcribing any
    /// recording in the same meeting.
    func cancelPostTranscriptionWork(for meetingID: UUID?) {
        guard let meetingID else { return }
        let staleRecordingIDs = postTranscriptionMeetingIDs.compactMap { recordingID, candidateMeetingID in
            candidateMeetingID == meetingID ? recordingID : nil
        }
        for recordingID in staleRecordingIDs {
            postTranscriptionTasks[recordingID]?.cancel()
            postTranscriptionPhases[recordingID] = nil
        }
    }

    private func shouldGenerateAITitle(for meeting: Meeting, settings: AppSettings) -> Bool {
        meeting.aiTitle == nil
            && meeting.hasAnyTranscript
            && settings.aiProvider.isUsable
    }

    private func shouldGenerateWiki(settings: AppSettings) -> Bool {
        settings.wikiEnabled
            && settings.aiProvider.isUsable
    }

    /// Settle a run that ended in cancellation. Which of the two cancellation
    /// kinds it was is recorded in `stoppingIDs` by `stopTranscription`, and both
    /// the `CancellationError` and the `AppError`-wrapped path land here — they
    /// must stay in agreement, which is why this is one function.
    private func finishCancelled(id recordingID: UUID, didStart: Bool) {
        // A cancelled preflight has no new transcript or checkpoint to settle.
        guard didStart else {
            stoppingIDs.remove(recordingID)
            return
        }
        guard let liveRecording = existingRecording(id: recordingID) else {
            stoppingIDs.remove(recordingID)
            AppLog.transcription.atNotice.notice("VM: transcribe cancelled for deleted recording id=\(recordingID, privacy: .public)")
            return
        }
        if stoppingIDs.remove(recordingID) != nil {
            // Full stop: discard the checkpoint so the next run starts fresh.
            liveRecording.transcriptionCheckpointData = nil
            liveRecording.transcriptionStatus = .none
            AppLog.transcription.atNotice.notice("VM: transcribe stopped id=\(recordingID, privacy: .public)")
        } else {
            // Paused: chunk progress is already checkpointed and `.pending`
            // gets picked up by the next foreground resume pass.
            liveRecording.transcriptionStatus = .pending
            AppLog.transcription.atNotice.notice("VM: transcribe paused id=\(recordingID, privacy: .public)")
        }
        persist()
    }

    /// Persist a finished pipeline run: replace any existing transcript, mark
    /// the recording done, and drop its resume checkpoint.
    ///
    /// Throws if the new segments can't be encoded (`JSONStorage.
    /// encodeAuthoritative`), checked before touching the existing
    /// transcript so a bad result can't destroy a still-valid one.
    private func saveTranscript(_ output: TranscriptionService.Output, for recording: Recording) throws -> Bool {
        guard let segmentsData = JSONStorage.encodeAuthoritative(output.segments) else {
            throw AppError.persistenceFailed(NSLocalizedString("error.transcript_encode_failed", comment: "Encode failed"))
        }

        // Replace any existing transcript. Detach the old one first: a
        // `delete` isn't applied to the relationship until the next save, so
        // without this `recording.transcript` still points at the old
        // transcript when the new one's inverse is established — which traps
        // with "relationship already has a value but it's not the target".
        if let existing = recording.transcript {
            recording.transcript = nil
            modelContext.delete(existing)
        }
        // Assigning `recording` establishes the relationship; `segments`
        // stays at its `[]` default, overwritten below with the
        // already-encoded, pre-checked bytes.
        let transcript = Transcript(recording: recording, language: output.language)
        transcript.segmentsData = segmentsData
        // Written in the same save as the segments, so a transcript can never
        // be durable while the record of how it was produced is missing. A
        // failed encode leaves it `nil` — "unknown", which is what a reader
        // must not be able to mistake for "clean" — instead of failing the
        // save and losing the transcript over a diagnostic payload.
        transcript.pipelineReportData = JSONStorage.encodeAuthoritative(output.report)
        if transcript.pipelineReportData == nil {
            AppLog.transcription.atError.error("VM: pipeline report encode failed; transcript stored without a run report")
        }
        modelContext.insert(transcript)
        recording.transcriptionStatus = .done
        recording.transcriptionCheckpointData = nil
        // Clear the AI title so re-transcription regenerates it from the new transcript.
        recording.meeting?.aiTitle = nil

        // Do not persist biometric voiceprints before a consent flow exists.
        // This clears this recording's previous vectors on retranscription.
        recording.speakerVoiceprints = SpeakerPrivacyPolicy.voiceprintsForStorage(output.speakerVoiceprints)
        syncSpeakers(for: recording.meeting)
        if let failure = modelContext.saveOrError() {
            self.error = failure
            return false
        }
        return true
    }

    /// Whether an `AppError` should pause transcription (→ `.pending`) rather
    /// than fail it. Only explicit task cancellation is resumable; a timeout can
    /// mean the provider processed a paid request whose response was lost.
    static func isResumableCancellation(_ error: AppError) -> Bool {
        if case .networkError(let urlError) = error {
            return urlError.code == .cancelled
        }
        return false
    }

    /// A concise, log-friendly description of the failure category so logs and
    /// bug reports can distinguish missing keys, API errors, network issues, etc.
    private static func logContext(for error: AppError) -> String {
        switch error {
        case .noAPIKey(let provider):
            return "missing API key for \(provider)"
        case .apiError(let status, let message):
            return "provider API error \(status): \(message)"
        case .networkError(let urlError):
            return "network error \(urlError.code.rawValue): \(urlError.localizedDescription)"
        case .transcriptionFailed(let detail):
            return "transcription engine failed: \(detail)"
        case .audioError(let detail):
            return "audio error: \(detail)"
        case .decodingError(let detail):
            return "decoding error: \(detail)"
        case .resourceUnavailable(let detail):
            return "resource unavailable: \(detail)"
        case .transcriptIntegrityFailed(let reason):
            return "integrity gate rejected output: \(reason)"
        default:
            return error.errorDescription ?? "unknown"
        }
    }

    /// Start every recording left `.pending` — interrupted mid-transcription
    /// with its progress checkpointed. Called when the app becomes active;
    /// safe to call repeatedly (in-flight recordings are skipped by the
    /// re-entrancy guards).
    @discardableResult
    func resumePendingTranscriptions(inBackground: Bool = false) -> [Task<Void, Never>] {
        let pendingRaw = TranscriptionStatus.pending.rawValue
        let descriptor = FetchDescriptor<Recording>(
            predicate: #Predicate { $0.transcriptionStatusRaw == pendingRaw }
        )
        guard let pending = try? modelContext.fetch(descriptor), !pending.isEmpty else { return [] }
        AppLog.transcription.atNotice.notice("VM: resuming \(pending.count, privacy: .public) pending transcription(s)")
        var started: [Task<Void, Never>] = []
        for recording in pending where recording.isRecordedOnThisDevice && transcriptionTasks[recording.id] == nil {
            let route = route(for: recording)
            if inBackground, !route.canRunInBackground { continue }
            if let task = start(recording, route: route, trigger: .automatic) {
                started.append(task)
            }
        }
        return started
    }

    /// Snapshot the whole batch before the first suspension. A settings change
    /// during the first segment must not change the rest of this user action.
    func retranscribeAll(_ meeting: Meeting) async {
        let batch = meeting.recordings.sorted { $0.recordedAt < $1.recordedAt }.map { ($0, route(for: $0)) }
        for (recording, route) in batch {
            let started = start(recording, route: route, trigger: .manual)
            await (started ?? transcriptionTasks[recording.id])?.value
        }
    }
}
