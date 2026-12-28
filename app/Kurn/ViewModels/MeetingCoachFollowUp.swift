//
//  MeetingCoachFollowUp.swift
//  Kurn
//
//  After a meeting-coach recording is saved: transcribe the whole recording
//  again with `gpt-transcribe` (Traditional-Chinese prompt, output converted
//  to Traditional) into the recording's `Transcript` — the formal transcript
//  that summary, detail and export read, which also covers any live gaps —
//  then write the post-meeting summary with the card model. The live
//  transcript stays in `CoachRecord` as the original.
//
//  Both calls run under `AIProvider.meetingCoach`, i.e. through the Worker
//  (or, in DEBUG, straight to OpenAI), and their spend is added to the
//  recording's `CoachRecord` under their own steps so the meeting's coach spend is complete.
//
//  It lives in ViewModels/ because it drives `SummaryViewModel`, which owns
//  summary persistence and the Summary tab's progress state.
//

import Foundation
import KurnCore
import SwiftData

@MainActor
final class MeetingCoachFollowUp {
    private let transcription: TranscriptionCoordinator

    init(transcription: TranscriptionCoordinator) {
        self.transcription = transcription
    }

    func start(meeting: Meeting, recordingID: UUID) {
        guard let recording = meeting.recordings.first(where: { $0.id == recordingID }) else { return }
        if transcription.startTranscription(recording, trigger: .automatic) == nil {
            AppLog.transcription.atNotice.notice("MeetingCoachFollowUp: formal transcript not started id=\(recording.id, privacy: .public)")
        }
    }

    /// Called by `TranscriptionCoordinator.onCoachTranscriptCommitted` once this run's formal
    /// transcript has been committed — including when that happens later via resume or retry.
    static func finishAfterTranscript(
        meeting: Meeting,
        recording: Recording,
        summaries: SummaryViewModel,
        resolveSummaryProvider: ProviderFactory.LLMResolver? = nil
    ) {
        let recordingID = recording.id
        let record = meeting.coachRecords.first { $0.recordingID == recordingID }
            ?? (try? recording.modelContext?.fetch(
                FetchDescriptor<CoachRecord>(predicate: #Predicate { $0.recordingID == recordingID })
            ))?.first
        let recordID = record?.id
        let context = recording.modelContext
        // shortcut: bills the whole recording at the list price; a resumed run that skipped
        // chunks is overcounted. Upgrade by summing the `usage.seconds` each chunk reports.
        let recordSpend: @MainActor (Double, CoachCostStep) -> Void = { addSpend($0, to: $1, recordID: recordID, in: context) }
        recordSpend(recording.duration / 60 * CoachPricing.transcribePerMinute, .formalTranscript)
        summaries.enqueueCoachSummary(for: meeting, recordID: recordID, resolveSummaryProvider: resolveSummaryProvider)
    }

    static func addSpend(_ usd: Double, to step: CoachCostStep, recordID: UUID?, in context: ModelContext?) {
        guard let recordID, let context, usd > 0 else { return }
        let descriptor = FetchDescriptor<CoachRecord>(predicate: #Predicate { $0.id == recordID })
        guard let record = try? context.fetch(descriptor).first, !record.isDeleted else { return }
        record.addCost(usd, to: step)
        if let failure = context.saveOrError() {
            AppLog.persistence.atError.error("MeetingCoachFollowUp: spend save failed code=\(failure.logCode, privacy: .public)")
        }
    }
}
