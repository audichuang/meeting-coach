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
    var isSummarizing = false
    /// True after the user asks to cancel a summary while the provider request
    /// is still unwinding.
    var isCancellingSummary = false
    /// Staged-summary progress as (stage, total) when a long transcript is
    /// being summarized in parts; nil for single-pass summaries.
    var summaryProgress: (stage: Int, total: Int)?
    /// Approximate words the model has written so far in the request in
    /// flight; nil until text starts arriving, and back to nil as each
    /// staged request begins.
    var summaryWordsReceived: Int?
    /// The readable, unformatted draft of the request in flight
    /// (`SummaryDraftPreview`), shown live while the model writes and
    /// replaced by the parsed summary when it finishes. Empty before the
    /// first fragment, and again as each staged request begins.
    var summaryDraft = ""
    /// When the request now in flight started, for the "thinking" timer
    /// shown until its first fragment arrives.
    var summaryRequestStartedAt: Date?
    /// Last applied `SummaryDraftSnapshot.sequence`; snapshots hop to the
    /// main actor independently, so an older one may land after a newer one.
    private var lastDraftSequence = 0
    /// True while an existing summary is being translated into another
    /// language. Independent of `isSummarizing`/`summaryTask`: translating a
    /// summary neither blocks nor is blocked by generating a new one, and it
    /// is always single-pass so it needs no staged progress.
    var isTranslatingSummary = false
    /// The source summary and target language of the in-flight translation,
    /// so the Summary tab can show *which* chip is translating rather than a
    /// generic spinner. Set together with `isTranslatingSummary`.
    var translatingSummaryID: UUID?
    var translationTargetLanguage: MeetingLanguage?
    /// The last summary or translation failure, for the meeting screen's
    /// `.errorAlert`.
    var error: AppError?

    /// Active summary task, owned here so the detail screen can cancel it.
    var summaryTask: Task<Void, Never>?
    /// Meeting id of the summary currently in flight, if any.
    private(set) var activeSummaryMeetingID: UUID?
    /// Active translation task. Not `private` —
    /// `SummaryViewModel+Translation.swift` needs it.
    var translationTask: Task<Void, Never>?
    /// Meeting id of the translation currently in flight, if any.
    var activeTranslationMeetingID: UUID?

    /// Coach recap requests that arrived while another summary was in flight,
    /// coalesced by meeting id so each pending meeting runs once with its latest transcripts.
    private struct QueuedCoachSummary {
        let meetingID: UUID
        let provider: AIProvider
        let model: String
        let template: SummaryTemplate
        let resolveProvider: ProviderFactory.LLMResolver?
    }
    private var pendingCoachSummaries: [QueuedCoachSummary] = []
    /// The coach recap now running, so a recording delete can put it back in the queue.
    private var activeCoachSummary: QueuedCoachSummary?
    /// Meeting ids of coach recaps queued or running, kept on disk so a recap the
    /// process died before finishing is started again at launch
    /// (`MeetingCoachFollowUp.resumePendingSummaries`). Ids only, no meeting content.
    private let pendingCoachDefaults: UserDefaults
    nonisolated static let pendingCoachSummariesKey = "coach.pendingSummaryMeetingIDs"
    nonisolated static let coachSummaryResumesKey = "coach.pendingSummaryResumes"
    /// A recap restarted this many times at launch is dropped, so a run the system keeps
    /// killing is not paid for again on every launch (H-I6).
    nonisolated static let maxCoachSummaryResumes = 3

    /// Not `private` — `SummaryViewModel+Translation.swift` needs these.
    let modelContext: ModelContext
    let summaryService: SummaryService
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
    func persist() {
        if let failure = modelContext.saveOrError() { error = failure }
    }

    // MARK: - Summary

    func startSummary(
        for meeting: Meeting,
        provider: AIProvider,
        model: String,
        template: SummaryTemplate,
        resolveProvider: ProviderFactory.LLMResolver? = nil
    ) {
        guard !isSummarizing else { return }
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
        provider: AIProvider,
        model: String,
        template: SummaryTemplate,
        resolveProvider: ProviderFactory.LLMResolver? = nil
    ) {
        rememberPendingCoachSummary(meeting.id)
        let queued = QueuedCoachSummary(
            meetingID: meeting.id,
            provider: provider,
            model: model,
            template: template,
            resolveProvider: resolveProvider
        )
        guard isSummarizing else {
            beginSummary(
                for: meeting,
                provider: provider,
                model: model,
                template: template,
                resolveProvider: resolveProvider,
                coachRequest: queued
            )
            return
        }
        if let index = pendingCoachSummaries.firstIndex(where: { $0.meetingID == meeting.id }) {
            pendingCoachSummaries[index] = queued
        } else {
            pendingCoachSummaries.append(queued)
        }
    }

    private func beginSummary(
        for meeting: Meeting,
        provider: AIProvider,
        model: String,
        template: SummaryTemplate,
        resolveProvider: ProviderFactory.LLMResolver?,
        coachRequest: QueuedCoachSummary? = nil
    ) {
        isSummarizing = true
        isCancellingSummary = false
        activeSummaryMeetingID = meeting.id
        activeCoachSummary = coachRequest
        summaryProgress = nil
        resetSummaryDraft()
        summaryRequestStartedAt = Date()
        summaryTask = Task { [weak self, meeting] in
            await self?.generateSummary(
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
            beginSummary(
                for: meeting,
                provider: next.provider,
                model: next.model,
                template: next.template,
                resolveProvider: next.resolveProvider,
                coachRequest: next
            )
            return
        }
    }

    func cancelSummary() {
        guard isSummarizing else { return }
        isCancellingSummary = true
        summaryTask?.cancel()
    }

    /// Cancels any running summary or translation and drops any queued coach
    /// recaps belonging to `meetingIDs`. Unrelated meetings keep running.
    func cancelSummaries(for meetingIDs: Set<UUID>) {
        guard !meetingIDs.isEmpty else { return }
        pendingCoachSummaries.removeAll { meetingIDs.contains($0.meetingID) }
        meetingIDs.forEach(forgetPendingCoachSummary)
        if let activeID = activeSummaryMeetingID, meetingIDs.contains(activeID) {
            cancelSummary()
        }
        if let activeTranslationID = activeTranslationMeetingID, meetingIDs.contains(activeTranslationID) {
            cancelTranslateSummary()
        }
    }

    /// A recording of these meetings was deleted. A summary already running may have read its
    /// transcript, so it stops; a coach recap goes back to the front of the queue to rerun on
    /// the transcripts left, and queued recaps stay (they read transcripts only when they start).
    func restartSummaries(afterRecordingDeletedIn meetingIDs: Set<UUID>) {
        guard let activeID = activeSummaryMeetingID, meetingIDs.contains(activeID) else { return }
        if let coach = activeCoachSummary,
           existingMeeting(id: activeID)?.hasAnyTranscript == true,
           !pendingCoachSummaries.contains(where: { $0.meetingID == activeID }) {
            pendingCoachSummaries.insert(coach, at: 0)
        }
        cancelSummary()
    }

    /// Cancels every running and queued summary or translation (e.g. Delete All Data).
    func cancelAllSummaries() {
        pendingCoachSummaries.removeAll()
        pendingCoachDefaults.removeObject(forKey: Self.pendingCoachSummariesKey)
        pendingCoachDefaults.removeObject(forKey: Self.coachSummaryResumesKey)
        cancelSummary()
        cancelTranslateSummary()
    }

    /// Coach recaps that were queued or running when the process last ended.
    var pendingCoachSummaryMeetingIDs: [UUID] {
        (pendingCoachDefaults.stringArray(forKey: Self.pendingCoachSummariesKey) ?? []).compactMap(UUID.init(uuidString:))
    }

    private func rememberPendingCoachSummary(_ meetingID: UUID) {
        let ids = pendingCoachSummaryMeetingIDs
        guard !ids.contains(meetingID) else { return }
        pendingCoachDefaults.set((ids + [meetingID]).map(\.uuidString), forKey: Self.pendingCoachSummariesKey)
    }

    /// Counts one launch-time restart of `meetingID`'s recap; false once it has used them all.
    func claimCoachSummaryResume(_ meetingID: UUID) -> Bool {
        var resumes = pendingCoachDefaults.dictionary(forKey: Self.coachSummaryResumesKey) as? [String: Int] ?? [:]
        let used = resumes[meetingID.uuidString, default: 0]
        guard used < Self.maxCoachSummaryResumes else { return false }
        resumes[meetingID.uuidString] = used + 1
        pendingCoachDefaults.set(resumes, forKey: Self.coachSummaryResumesKey)
        return true
    }

    func forgetPendingCoachSummary(_ meetingID: UUID) {
        if var resumes = pendingCoachDefaults.dictionary(forKey: Self.coachSummaryResumesKey) as? [String: Int],
           resumes.removeValue(forKey: meetingID.uuidString) != nil {
            pendingCoachDefaults.set(resumes, forKey: Self.coachSummaryResumesKey)
        }
        let ids = pendingCoachSummaryMeetingIDs
        guard ids.contains(meetingID) else { return }
        pendingCoachDefaults.set(ids.filter { $0 != meetingID }.map(\.uuidString), forKey: Self.pendingCoachSummariesKey)
    }

    func existingMeeting(id meetingID: UUID) -> Meeting? {
        let descriptor = FetchDescriptor<Meeting>(predicate: #Predicate { $0.id == meetingID })
        guard let meeting = try? modelContext.fetch(descriptor).first, !meeting.isDeleted else {
            return nil
        }
        return meeting
    }

    private func generateSummary(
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
            isSummarizing = false
            isCancellingSummary = false
            activeSummaryMeetingID = nil
            activeCoachSummary = nil
            summaryProgress = nil
            resetSummaryDraft()
            summaryTask = nil
            // Finished, failed or cancelled: only a process death leaves the id behind.
            if !pendingCoachSummaries.contains(where: { $0.meetingID == meetingID }) {
                forgetPendingCoachSummary(meetingID)
            }
            drainNextCoachSummaryIfNeeded()
        }

        guard existingMeeting(id: meetingID) != nil else { return }

        guard !transcriptText.isEmpty else {
            error = .transcriptionFailed(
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
                onProgress: { [weak self] stage, total in
                    // Reported off the main actor; hop back before mutating state.
                    Task { @MainActor in self?.summaryProgress = (stage, total) }
                },
                onDraft: { [weak self] snapshot in
                    Task { @MainActor in self?.recordSummaryDraft(snapshot) }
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
            persist()
            AppLog.transcription.atNotice.notice("VM: summary done")
            appSettings?.recordSummaryTemplateUsed(template.id)
            // A failed save is surfaced through `error`; a rating request on
            // top of that alert would ask at the worst possible moment.
            if error == nil { reviewPrompt?.noteSuccessfulMoment() }
        } catch is CancellationError {
            AppLog.transcription.atNotice.notice("VM: summary cancelled")
        } catch let AppError.networkError(urlError) where urlError.code == .cancelled || Task.isCancelled || isCancellingSummary {
            AppLog.transcription.atNotice.notice("VM: summary cancelled")
        } catch let appError as AppError {
            guard existingMeeting(id: meetingID) != nil else {
                AppLog.transcription.atNotice.notice("VM: summary cancelled")
                return
            }
            error = appError
            AppLog.transcription.atError.error("VM: summary failed code=\(appError.logCode, privacy: .public)")
        } catch {
            guard existingMeeting(id: meetingID) != nil else {
                AppLog.transcription.atNotice.notice("VM: summary cancelled")
                return
            }
            self.error = .apiError(statusCode: 0, message: error.localizedDescription)
            AppLog.transcription.atError.error("VM: summary failed code=unexpected")
        }
    }

    /// Apply a draft update from the stream. Dropped when it lands after
    /// the run finished (the `defer` above already cleared state) or after a
    /// newer update, so a late hop can't resurrect stale text. An empty
    /// draft opens a new request and restarts the "thinking" timer.
    func recordSummaryDraft(_ snapshot: SummaryDraftSnapshot) {
        guard isSummarizing, snapshot.sequence > lastDraftSequence else { return }
        lastDraftSequence = snapshot.sequence
        if snapshot.text.isEmpty, !summaryDraft.isEmpty || summaryRequestStartedAt == nil {
            summaryRequestStartedAt = Date()
        }
        summaryDraft = snapshot.text
        summaryWordsReceived = snapshot.words > 0 ? snapshot.words : nil
    }

    private func resetSummaryDraft() {
        summaryDraft = ""
        summaryWordsReceived = nil
        summaryRequestStartedAt = nil
        lastDraftSequence = 0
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
        guard let meeting = existingMeeting(id: meetingID) else {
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
