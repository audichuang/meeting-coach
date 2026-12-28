//
//  MeetingDetailActions.swift
//  Kurn
//
//  Playback, transcription, summary, sharing, and deletion actions for
//  `MeetingDetailView`. Isolated here so the main view file stays under
//  SwiftLint's file-length limit.
//

import SwiftUI
import KurnCore

extension MeetingDetailView {

    // `meeting.recordings` itself is not used here: SwiftData doesn't refresh
    // the in-memory relationship array on this already-on-screen `Meeting`
    // when a `Recording` sets its inverse from the child side (as the recorder
    // sheet does), so a segment just added wouldn't show up until the meeting
    // was refetched. `queriedRecordings` is a `@Query` instead, which re-runs
    // against the store on every context save.
    var sortedRecordings: [Recording] {
        queriedRecordings
    }

    var totalDuration: TimeInterval {
        sortedRecordings.reduce(0) { $0 + $1.duration }
    }

    var hasAnyTranscript: Bool {
        sortedRecordings.contains { $0.transcript?.segments.isEmpty == false }
    }

    /// Mirrors `Meeting.startOffset(of:)`, sourced from `sortedRecordings`
    /// (the live `@Query`) instead of `meeting.recordings`.
    func startOffset(of recording: Recording) -> TimeInterval {
        sortedRecordings
            .prefix { $0.id != recording.id }
            .reduce(0) { $0 + $1.duration }
    }

    /// Citation tap in the Chat tab: switch to the transcript and seek the
    /// source recording to the cited moment (converting the absolute meeting
    /// timestamp back to recording-relative time).
    func jumpToCitation(_ hit: SemanticSearchService.Hit) {
        guard let recording = sortedRecordings.first(where: { $0.id == hit.recordingID }) else { return }
        jump(to: recording, at: max(0, hit.start - startOffset(of: recording)))
    }

    /// Shows the transcript at `time` (recording-relative) and plays from there.
    func jump(to recording: Recording, at time: TimeInterval) {
        tab = .transcript
        transcriptScrollTarget = recording.transcript?.segments.segmentID(at: time)
        playback.seek(recording, to: time)
    }

    /// Tap on a `[mm:ss]` cited in a full-context answer: find the recording
    /// whose span contains that absolute meeting time and seek into it.
    func jumpToTime(_ absolute: TimeInterval) {
        for recording in sortedRecordings {
            let offset = startOffset(of: recording)
            if absolute >= offset && absolute <= offset + recording.duration {
                jump(to: recording, at: max(0, absolute - offset))
                return
            }
        }
    }

    /// The summary currently shown in the Summary tab — used both for
    /// rendering and for export, so the two can never disagree.
    var selectedSummary: Summary? {
        meeting.summaries.first { $0.id == selectedSummaryID } ?? meeting.latestSummary
    }

    @ViewBuilder
    var playbackBlockedToast: some View {
        if let noticeID = playback.blockedNoticeID {
            Label(
                PlaybackBlockReason.recordingInProgress.message,
                systemImage: "mic.fill"
            )
            .font(.footnote.weight(.medium))
            .foregroundStyle(Theme.textPrimary)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .glassEffect(.regular, in: .capsule)
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
            .task(id: noticeID) { await playback.dismissNoticeAfterDelay(noticeID) }
            .accessibilityIdentifier("detail.playback.blocked_notice")
        }
    }

    func syncItem(_ recording: Recording) -> LibraryFileSync.Item {
        RecordingAudioFetch.item(for: recording)
    }

    func transferState(_ recording: Recording) -> LibraryFileState? {
        guard let librarySync, librarySync.isEnabled, recording.isReadyForConsumption else { return nil }
        let state = librarySync.fileStates[recording.fileName]
        if librarySync.accountAvailable == false, state != .backedUp { return .waitingForAccount }
        if let state { return state }
        return FileManager.default.fileExists(atPath: recording.fileURL.path) ? nil : .notOnThisDevice
    }

    func startTranscription(_ recording: Recording) {
        guard recording.isReadyForConsumption else { return }
        // A deliberate user action gets a fresh automatic-resume budget,
        // regardless of how many unattended attempts already failed (H4).
        transcription?.resetAutomaticResumeBudget(for: recording)
        // The coordinator fetches synced audio and owns the cancellable run.
        transcription?.startTranscription(
            recording,
            language: meeting.language,
            config: settings.pipelineConfiguration
        )
    }

    func retryCaptureRecovery(_ recording: Recording) {
        Task {
            if let error = await RecordingRecovery.retryRecovery(for: recording, context: modelContext) {
                actionError = error
            }
        }
    }

    func cancelTranscription(_ recording: Recording) {
        transcription?.cancelTranscription(recording)
    }

    func stopTranscription(_ recording: Recording) {
        transcription?.stopTranscription(recording)
    }

    func retranscribe(_ recording: Recording) {
        // `transcribe` replaces any existing transcript for this recording.
        startTranscription(recording)
    }

    func retranscribeAll() {
        guard let transcription else { return }
        Task {
            await transcription.retranscribeAll(
                meeting,
                language: meeting.language,
                config: settings.pipelineConfiguration
            )
        }
    }

    /// Whether the overflow menu should offer a wiki action at all — needs a
    /// transcript to condense and a usable provider, same gate
    /// `TranscriptionCoordinator.shouldGenerateWiki` uses for the automatic
    /// post-transcription pass. Deliberately not also gated on
    /// `settings.wikiEnabled`: a meeting missing its wiki because generation
    /// was off (or blocked) when it transcribed should still be one tap away
    /// from getting one, without the user first hunting down the toggle.
    var canGenerateWiki: Bool {
        hasAnyTranscript && settings.aiProvider.isUsable
    }

    var isGeneratingWiki: Bool {
        wiki.generatingMeetingIDs.contains(meeting.id)
    }

    /// Build (or rebuild) this meeting's wiki article from its own overflow
    /// menu, so getting one back doesn't require a trip to Settings → Wiki
    /// and a full "Rebuild All" over every other meeting too. Always
    /// explicit and forced: a deliberate per-meeting tap should run
    /// regardless of the provider circuit breaker or a matching content
    /// hash, the same way `WikiCoordinator.rebuildWiki()` treats every
    /// meeting it touches.
    func regenerateWiki() {
        Task { await wiki.generate(meeting, trigger: .explicit, force: true) }
    }

    /// Same gate as `canGenerateWiki`, for the AI title action.
    var canGenerateTitle: Bool {
        hasAnyTranscript && settings.aiProvider.isUsable
    }

    var isGeneratingTitle: Bool {
        transcription?.isGeneratingTitle(for: meeting) ?? false
    }

    /// Build (or rebuild) this meeting's AI title from its own overflow
    /// menu — the title analogue of `regenerateWiki()` above, and for the
    /// same reason: an automatic title that never ran (off, blocked, or the
    /// meeting predates the feature) shouldn't need a trip anywhere else to
    /// get one.
    func regenerateTitle() {
        transcription?.regenerateTitle(for: meeting, settings: settings)
    }

    func generateSummary() {
        showingTemplatePicker = true
    }

    func runSummary(with template: SummaryTemplate) {
        settings.lastSummaryTemplateID = template.id
        let provider = settings.aiProvider
        let model = settings.summaryModel(for: provider)
        summaries.startSummary(
            for: meeting,
            provider: provider,
            model: model,
            template: template
        )
    }

    func runTranslateSummary(_ summary: Summary, to language: MeetingLanguage) {
        let provider = settings.aiProvider
        let model = settings.summaryModel(for: provider)
        summaries.startTranslateSummary(
            source: summary,
            meeting: meeting,
            targetLanguage: language,
            provider: provider,
            model: model
        )
    }

    func deleteSummary(_ summary: Summary) {
        let wasSelected = selectedSummaryID == summary.id
        do throws(AppError) {
            try MeetingLibrary(context: modelContext).deleteSummary(summary)
        } catch {
            actionError = error
        }
        if wasSelected {
            selectedSummaryID = meeting.latestSummary?.id
        }
    }

    func deleteRecording(_ recording: Recording) {
        playback.stop(for: recording)
        playback.enhancement.cancel(recording)
        do throws(AppError) {
            try (meetingLibrary ?? MeetingLibrary(context: modelContext)).deleteRecording(recording)
        } catch {
            actionError = error
        }
    }

    func deletePhoto(_ photo: MeetingPhoto) {
        if presentedPhoto?.id == photo.id { presentedPhoto = nil }
        do throws(AppError) {
            try MeetingLibrary(context: modelContext).deletePhoto(photo)
        } catch {
            actionError = error
        }
    }

    func placeholder(icon: String, title: String, subtitle: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: icon).font(.largeTitle).foregroundStyle(Theme.textTertiary)
                .accessibilityHidden(true)
            Text(title).font(.headline).foregroundStyle(Theme.textPrimary)
            Text(subtitle).font(.subheadline).foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity).padding(.top, 60)
    }
}
