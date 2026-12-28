//
//  SummaryViewModel.swift
//  Kurn
//
//  Generating and translating a meeting's summaries — the Summary tab's work.
//  Split out of the old `SummaryViewModel`, which also owned every
//  transcription run; that half is now `TranscriptionCoordinator`
//  (Application/), because the background processing window drives it too,
//  while only the meeting screen ever starts a summary.
//
//  H4: a staged (map-reduce) summary run's map-stage checkpoint
//  (`Meeting.summaryMapCheckpoint`) is read as a resume seed before the run
//  starts and durably saved after every completed block, gating forward
//  progress the same way `TranscriptionCoordinator+ResumeBudget.swift` does
//  for transcription chunks — see `storeSummaryMapCheckpointDurably` below.
//

import Foundation
import KurnCore
import Observation
import SwiftData

@MainActor
@Observable
final class SummaryViewModel {
    struct MeetingState {
        let generation: Generation?
        let generatingElsewhere: Bool
        let translationTarget: MeetingLanguage?
        let translatingElsewhere: Bool
        let error: AppError?
    }

    /// Stream callbacks capture their own run, so delayed updates never reach the next meeting.
    @MainActor @Observable
    final class Generation {
        let meetingID: UUID
        fileprivate(set) var isCancelling = false
        fileprivate(set) var progress: (stage: Int, total: Int)?
        private(set) var words: Int?
        private(set) var draft = ""
        private(set) var startedAt = Date()
        private var lastSequence = 0

        init(meetingID: UUID) {
            self.meetingID = meetingID
        }

        func recordDraft(_ snapshot: SummaryDraftSnapshot) {
            guard snapshot.sequence > lastSequence else { return }
            lastSequence = snapshot.sequence
            if snapshot.text.isEmpty, !draft.isEmpty { startedAt = Date() }
            draft = snapshot.text
            words = snapshot.words > 0 ? snapshot.words : nil
        }
    }

    @ObservationIgnored var isErasingLibrary = false
    private var generation: Generation?
    private var translation: (meetingID: UUID, target: MeetingLanguage)?
    private var errors: [UUID: AppError] = [:]
    private var summaryTask: Task<Void, Never>?
    private var translationTask: Task<Void, Never>?

    func state(for meetingID: UUID) -> MeetingState {
        MeetingState(
            generation: generation?.meetingID == meetingID ? generation : nil,
            generatingElsewhere: generation.map { $0.meetingID != meetingID } ?? false,
            translationTarget: translation?.meetingID == meetingID ? translation?.target : nil,
            translatingElsewhere: translation.map { $0.meetingID != meetingID } ?? false,
            error: errors[meetingID]
        )
    }

    func clearError(for meetingID: UUID) {
        errors[meetingID] = nil
    }

    func waitUntilIdle() async {
        while let task = summaryTask ?? translationTask { await task.value }
    }

    /// Coach recap requests that arrived while another summary was in flight,
    /// coalesced by meeting id so each pending meeting runs once with its latest transcripts.
    private struct QueuedCoachSummary {
        let meetingID: UUID
        let resolveProvider: ProviderFactory.LLMResolver
    }
    private var pendingCoachSummaries: [QueuedCoachSummary] = []
    /// The coach recap now running, so a recording delete can put it back in the queue.
    private var activeCoachSummary: QueuedCoachSummary?
    /// Meeting ids of coach recaps queued or running, kept on disk so a recap the
    /// process died before finishing is started again at launch. Ids only, no meeting content.
    private let pendingCoachDefaults: UserDefaults
    nonisolated static let pendingCoachSummariesKey = "coach.pendingSummaryMeetingIDs"
    nonisolated static let coachSummaryResumesKey = "coach.pendingSummaryResumes"
    /// A recap restarted this many times at launch is dropped, so a run the system keeps
    /// killing is not paid for again on every launch (H-I6).
    nonisolated static let maxCoachSummaryResumes = 3

    let modelContext: ModelContext
    private let summaryService: SummaryService
    /// Records which template was used (`UsageStats`). `nil` only in tests.
    let appSettings: AppSettings?
    /// Told about each summary written, to time the App Store rating
    /// request. `nil` only in tests.
    let reviewPrompt: ReviewPromptCoordinator?

    init(
        modelContext: ModelContext,
        appSettings: AppSettings? = nil,
        reviewPrompt: ReviewPromptCoordinator? = nil,
        summaryService: SummaryService = SummaryService(),
        pendingCoachDefaults: UserDefaults = .standard
    ) {
        self.modelContext = modelContext
        self.pendingCoachDefaults = pendingCoachDefaults
        self.appSettings = appSettings
        self.reviewPrompt = reviewPrompt
        self.summaryService = summaryService
    }

    /// Persist pending model changes, surfacing a failure through `error`
    /// instead of dropping it.
    private func persist(for meetingID: UUID) {
        if let failure = modelContext.saveOrError() { errors[meetingID] = failure }
    }

    // MARK: - Summary

    func startSummary(
        for meeting: Meeting,
        provider: AIProvider,
        model: String,
        template: SummaryTemplate,
        resolveProvider: ProviderFactory.LLMResolver? = nil
    ) {
        guard !isErasingLibrary, generation == nil else { return }
        beginSummary(
            for: meeting,
            provider: provider,
            model: model,
            template: template,
            resolveProvider: resolveProvider
        )
    }

    /// Starts a coach recap immediately when idle, or queues it behind the
    /// in-flight summary so automatic recaps are never silently dropped.
    /// Multiple queued requests for the same meeting coalesce into one run
    /// using the latest transcripts when its turn arrives.
    func enqueueCoachSummary(
        for meeting: Meeting,
        recordID: UUID?,
        resolveSummaryProvider: ProviderFactory.LLMResolver? = nil
    ) {
        guard !isErasingLibrary else { return }
        let context = meeting.modelContext
        let recordSpend: @MainActor (Double, CoachCostStep) -> Void = { [weak self] usd, step in
            guard let self, !self.isErasingLibrary else { return }
            MeetingCoachFollowUp.addSpend(usd, to: step, recordID: recordID, in: context)
        }
        let resolver: ProviderFactory.LLMResolver = resolveSummaryProvider ?? { _, model in
            let backend = CoachBackend.current()
            try backend?.requireReady()
            try LLMHTTP.requireAPIKey(backend?.token ?? "", provider: .meetingCoach)
            guard let backend else { throw AppError.invalidProviderURL }
            return CoachSummaryProvider(client: CoachResponsesClient(backend: backend), model: model) { usage in
                var meter = CoachCostMeter()
                meter.addTokens(model: model, usage: usage, step: .summary)
                Task { await recordSpend(meter.totalUSD, .summary) }
            }
        }
        rememberPendingCoachSummary(meeting.id)
        let queued = QueuedCoachSummary(meetingID: meeting.id, resolveProvider: resolver)
        guard generation != nil else {
            beginCoachSummary(queued, for: meeting)
            return
        }
        if let index = pendingCoachSummaries.firstIndex(where: { $0.meetingID == meeting.id }) {
            pendingCoachSummaries[index] = queued
        } else {
            pendingCoachSummaries.append(queued)
        }
    }

    private func beginCoachSummary(_ request: QueuedCoachSummary, for meeting: Meeting) {
        beginSummary(
            for: meeting, provider: .meetingCoach, model: CoachPricing.cardModel,
            template: .meetingCoach, resolveProvider: request.resolveProvider, coachRequest: request
        )
    }

    private func beginSummary(
        for meeting: Meeting,
        provider: AIProvider,
        model: String,
        template: SummaryTemplate,
        resolveProvider: ProviderFactory.LLMResolver?,
        coachRequest: QueuedCoachSummary? = nil
    ) {
        let run = Generation(meetingID: meeting.id)
        generation = run
        activeCoachSummary = coachRequest
        summaryTask = Task { [weak self, meeting] in
            await self?.generateSummary(
                run: run,
                for: meeting,
                provider: provider,
                model: model,
                template: template,
                service: resolveProvider.map { SummaryService(resolveProvider: $0) }
            )
        }
    }

    private func drainNextCoachSummaryIfNeeded() {
        while !pendingCoachSummaries.isEmpty {
            let next = pendingCoachSummaries.removeFirst()
            guard let meeting = existingMeeting(id: next.meetingID) else { continue }
            beginCoachSummary(next, for: meeting)
            return
        }
    }

    func cancelSummary(for meetingID: UUID) {
        guard let generation, generation.meetingID == meetingID else { return }
        generation.isCancelling = true
        summaryTask?.cancel()
    }

    /// Cancels any running summary or translation and drops any queued coach
    /// recaps belonging to `meetingIDs`. Unrelated meetings keep running.
    func cancelSummaries(for meetingIDs: Set<UUID>) {
        guard !meetingIDs.isEmpty else { return }
        pendingCoachSummaries.removeAll { meetingIDs.contains($0.meetingID) }
        for id in meetingIDs {
            forgetPendingCoachSummary(id)
            clearError(for: id)
            cancelSummary(for: id)
            cancelTranslation(for: id)
        }
    }

    /// A recording of these meetings was deleted. A summary already running may have read its
    /// transcript, so it stops; a coach recap goes back to the front of the queue to rerun on
    /// the transcripts left, and queued recaps stay (they read transcripts only when they start).
    func restartSummaries(afterRecordingDeletedIn meetingIDs: Set<UUID>) {
        for id in meetingIDs { cancelTranslation(for: id) }
        guard let activeID = generation?.meetingID, meetingIDs.contains(activeID) else { return }
        if let coach = activeCoachSummary,
           existingMeeting(id: activeID)?.hasAnyTranscript == true,
           !pendingCoachSummaries.contains(where: { $0.meetingID == activeID }) {
            pendingCoachSummaries.insert(coach, at: 0)
        }
        cancelSummary(for: activeID)
    }

    /// Cancels every running and queued summary or translation (e.g. Delete All Data).
    func cancelAllSummaries() {
        pendingCoachSummaries.removeAll()
        pendingCoachDefaults.removeObject(forKey: Self.pendingCoachSummariesKey)
        pendingCoachDefaults.removeObject(forKey: Self.coachSummaryResumesKey)
        errors.removeAll()
        if let generation { cancelSummary(for: generation.meetingID) }
        translationTask?.cancel()
    }

    /// Starts again every coach recap the last process queued but never finished
    /// (killed, or iOS reclaimed it). Run once per store at launch.
    func resumePendingSummaries(resolveSummaryProvider: ProviderFactory.LLMResolver? = nil) {
        for meetingID in pendingCoachSummaryMeetingIDs {
            guard let meeting = existingMeeting(id: meetingID), meeting.hasAnyTranscript,
                  claimCoachSummaryResume(meetingID) else {
                forgetPendingCoachSummary(meetingID)
                continue
            }
            let recordID = meeting.coachRecords.max { $0.createdAt < $1.createdAt }?.id
            enqueueCoachSummary(for: meeting, recordID: recordID, resolveSummaryProvider: resolveSummaryProvider)
        }
    }

    /// Coach recaps that were queued or running when the process last ended.
    private var pendingCoachSummaryMeetingIDs: [UUID] {
        (pendingCoachDefaults.stringArray(forKey: Self.pendingCoachSummariesKey) ?? []).compactMap(UUID.init(uuidString:))
    }

    private func rememberPendingCoachSummary(_ meetingID: UUID) {
        let ids = pendingCoachSummaryMeetingIDs
        guard !ids.contains(meetingID) else { return }
        pendingCoachDefaults.set((ids + [meetingID]).map(\.uuidString), forKey: Self.pendingCoachSummariesKey)
    }

    /// Counts one launch-time restart of `meetingID`'s recap; false once it has used them all.
    private func claimCoachSummaryResume(_ meetingID: UUID) -> Bool {
        var resumes = pendingCoachDefaults.dictionary(forKey: Self.coachSummaryResumesKey) as? [String: Int] ?? [:]
        let used = resumes[meetingID.uuidString, default: 0]
        guard used < Self.maxCoachSummaryResumes else { return false }
        resumes[meetingID.uuidString] = used + 1
        pendingCoachDefaults.set(resumes, forKey: Self.coachSummaryResumesKey)
        return true
    }

    private func forgetPendingCoachSummary(_ meetingID: UUID) {
        if var resumes = pendingCoachDefaults.dictionary(forKey: Self.coachSummaryResumesKey) as? [String: Int],
           resumes.removeValue(forKey: meetingID.uuidString) != nil {
            pendingCoachDefaults.set(resumes, forKey: Self.coachSummaryResumesKey)
        }
        let ids = pendingCoachSummaryMeetingIDs
        guard ids.contains(meetingID) else { return }
        pendingCoachDefaults.set(ids.filter { $0 != meetingID }.map(\.uuidString), forKey: Self.pendingCoachSummariesKey)
    }

    private func existingMeeting(id meetingID: UUID) -> Meeting? {
        let descriptor = FetchDescriptor<Meeting>(predicate: #Predicate { $0.id == meetingID })
        guard let meeting = try? modelContext.fetch(descriptor).first, !meeting.isDeleted else {
            return nil
        }
        return meeting
    }

    private func generateSummary(
        run: Generation,
        for meeting: Meeting,
        provider: AIProvider,
        model: String,
        template: SummaryTemplate,
        service: SummaryService? = nil
    ) async {
        // Assemble the prompt text on the main actor (reads SwiftData): the
        // transcript on one chronological timeline across every recording,
        // with its highlights and photos, followed by the text of the
        // meeting's attached documents.
        let transcriptText = meeting.assembledContextText()
        let title = meeting.title
        // `Meeting` isn't `Sendable`; the `onMapStageCompleted` closure below
        // is, so it captures this id and looks the meeting back up on the
        // main actor rather than capturing the model object itself.
        let meetingID = meeting.id

        defer {
            generation = nil
            activeCoachSummary = nil
            summaryTask = nil
            // Finished, failed or cancelled: only a process death leaves the id behind.
            if !pendingCoachSummaries.contains(where: { $0.meetingID == meetingID }) {
                forgetPendingCoachSummary(meetingID)
            }
            drainNextCoachSummaryIfNeeded()
        }

        guard !Task.isCancelled, existingMeeting(id: meetingID) != nil else { return }

        guard !transcriptText.isEmpty else {
            errors[meetingID] = .transcriptionFailed(
                NSLocalizedString("error.no_transcript", comment: "No transcript to summarize")
            )
            return
        }

        // A checkpoint from an earlier interrupted staged run (H4); a
        // structurally invalid one is treated the same as none, never
        // trusted. `SummaryMapRunner` itself checks the fuller identity
        // (content/provider/model/block-count) before actually resuming.
        let resumeCheckpoint = meeting.summaryMapCheckpoint.flatMap { $0.isStructurallyValid ? $0 : nil }

        AppLog.transcription.atNotice.notice("VM: summary start provider=\(provider.rawValue, privacy: .public) chars=\(transcriptText.count, privacy: .public)")
        do {
            let result = try await (service ?? summaryService).generate(
                transcriptText: transcriptText,
                meetingTitle: title,
                provider: provider,
                model: model,
                template: template,
                resume: resumeCheckpoint,
                onProgress: { [weak run] stage, total in
                    // Reported off the main actor; hop back before mutating state.
                    Task { @MainActor in run?.progress = (stage, total) }
                },
                onDraft: { [weak run] snapshot in
                    Task { @MainActor in run?.recordDraft(snapshot) }
                },
                onMapStageCompleted: { [weak self] checkpoint in
                    try await self?.storeSummaryMapCheckpointDurably(checkpoint, forMeetingID: meetingID)
                }
            )
            try Task.checkCancellation()
            guard let liveMeeting = existingMeeting(id: meetingID) else {
                throw CancellationError()
            }
            // Same reasoning as `saveTranscript`: fail before constructing
            // the summary, and reuse the existing `catch` below.
            guard let sectionsData = JSONStorage.encodeAuthoritative(result.sections) else {
                throw AppError.persistenceFailed(NSLocalizedString("error.summary_encode_failed", comment: "Encode failed"))
            }
            let summary = Summary(
                meeting: liveMeeting,
                templateName: template.displayName,
                provider: provider,
                model: model
            )
            summary.sectionsData = sectionsData
            modelContext.insert(summary)
            // The staged run (if any) is fully done — map notes and reduce
            // both succeeded — so the checkpoint that got it here no longer
            // describes work still owed (H4).
            liveMeeting.summaryMapCheckpoint = nil
            persist(for: meetingID)
            AppLog.transcription.atNotice.notice("VM: summary done")
            appSettings?.recordSummaryTemplateUsed(template.id)
            // A failed save is surfaced through `error`; a rating request on
            // top of that alert would ask at the worst possible moment.
            if errors[meetingID] == nil { reviewPrompt?.noteSuccessfulMoment() }
        } catch is CancellationError {
            AppLog.transcription.atNotice.notice("VM: summary cancelled")
        } catch let AppError.networkError(urlError) where urlError.code == .cancelled || Task.isCancelled {
            AppLog.transcription.atNotice.notice("VM: summary cancelled")
        } catch let appError as AppError {
            guard !Task.isCancelled, existingMeeting(id: meetingID) != nil else {
                AppLog.transcription.atNotice.notice("VM: summary cancelled")
                return
            }
            errors[meetingID] = appError
            AppLog.transcription.atError.error("VM: summary failed code=\(appError.logCode, privacy: .public)")
        } catch {
            guard !Task.isCancelled, existingMeeting(id: meetingID) != nil else {
                AppLog.transcription.atNotice.notice("VM: summary cancelled")
                return
            }
            errors[meetingID] = .apiError(statusCode: 0, message: error.localizedDescription)
            AppLog.transcription.atError.error("VM: summary failed code=unexpected")
        }
    }

    /// Persist a staged summary run's map-stage progress so an interruption
    /// resumes from the last completed block instead of re-condensing — for
    /// a cloud provider, re-paying for — every block from the start (H4).
    /// Throws (rather than merely logging) so a save failure gates forward
    /// progress: `SummaryMapRunner` awaits this before starting the next
    /// block, and a thrown error stops the run at the last durably-committed
    /// one, the same contract `storeCheckpointDurably` has for transcription.
    ///
    /// Takes the meeting's id rather than the `Meeting` itself: `Meeting`
    /// isn't `Sendable`, and this is called from the `@Sendable` closure
    /// `generateSummary` hands to `SummaryService.generate`.
    private func storeSummaryMapCheckpointDurably(_ checkpoint: SummaryMapCheckpoint, forMeetingID meetingID: UUID) throws {
        guard !Task.isCancelled, let meeting = existingMeeting(id: meetingID) else {
            throw CancellationError()
        }
        meeting.summaryMapCheckpoint = checkpoint
        do {
            try modelContext.save()
        } catch {
            throw AppError.persistenceFailed(error.localizedDescription)
        }
    }
}

extension SummaryViewModel {

    // MARK: - Summary translation

    func startTranslateSummary(
        source: Summary,
        meeting: Meeting,
        targetLanguage: MeetingLanguage,
        provider: AIProvider,
        model: String
    ) {
        guard !isErasingLibrary, translation == nil else { return }
        translation = (meeting.id, targetLanguage)
        translationTask = Task { [weak self] in
            await self?.translateSummary(
                source: source,
                meeting: meeting,
                targetLanguage: targetLanguage,
                provider: provider,
                model: model
            )
        }
    }

    func cancelTranslation(for meetingID: UUID) {
        guard translation?.meetingID == meetingID else { return }
        translationTask?.cancel()
    }

    private func translateSummary(
        source: Summary,
        meeting: Meeting,
        targetLanguage: MeetingLanguage,
        provider: AIProvider,
        model: String
    ) async {
        let sourceSections = source.sections
        let sourceTemplateName = source.templateName
        let meetingID = meeting.id

        defer {
            translation = nil
            translationTask = nil
        }

        guard !Task.isCancelled, existingMeeting(id: meetingID) != nil else { return }

        guard !sourceSections.isEmpty else {
            errors[meetingID] = .summaryTranslationFailed(
                NSLocalizedString("error.summary_translation_source_empty", comment: "Nothing to translate")
            )
            return
        }

        AppLog.transcription.atNotice.notice("VM: summary translation start provider=\(provider.rawValue, privacy: .public)")
        do {
            let result = try await summaryService.translate(
                sections: sourceSections,
                to: targetLanguage,
                provider: provider,
                model: model
            )
            try Task.checkCancellation()
            guard let liveMeeting = existingMeeting(id: meetingID) else {
                throw CancellationError()
            }
            guard let sectionsData = JSONStorage.encodeAuthoritative(result.sections) else {
                throw AppError.persistenceFailed(NSLocalizedString("error.summary_encode_failed", comment: "Encode failed"))
            }
            let label = sourceTemplateName?.isEmpty == false
                ? "\(sourceTemplateName!) (\(targetLanguage.displayName))"
                : targetLanguage.displayName
            let translated = Summary(
                meeting: liveMeeting,
                templateName: label,
                provider: provider,
                model: model
            )
            translated.sectionsData = sectionsData
            modelContext.insert(translated)
            persist(for: meetingID)
            AppLog.transcription.atNotice.notice("VM: summary translation done")
        } catch is CancellationError {
            AppLog.transcription.atNotice.notice("VM: summary translation cancelled")
        } catch let AppError.networkError(urlError) where urlError.code == .cancelled || Task.isCancelled {
            AppLog.transcription.atNotice.notice("VM: summary translation cancelled")
        } catch let appError as AppError {
            guard !Task.isCancelled, existingMeeting(id: meetingID) != nil else {
                AppLog.transcription.atNotice.notice("VM: summary translation cancelled")
                return
            }
            errors[meetingID] = appError
            AppLog.transcription.atError.error("VM: summary translation failed code=\(appError.logCode, privacy: .public)")
        } catch {
            guard !Task.isCancelled, existingMeeting(id: meetingID) != nil else {
                AppLog.transcription.atNotice.notice("VM: summary translation cancelled")
                return
            }
            errors[meetingID] = .apiError(statusCode: 0, message: error.localizedDescription)
            AppLog.transcription.atError.error("VM: summary translation failed code=unexpected")
        }
    }
}
