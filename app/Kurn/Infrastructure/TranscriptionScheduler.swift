//
//  TranscriptionScheduler.swift
//  Kurn
//
//  Schedules a `BGProcessingTask` to advance interrupted (`.pending`)
//  transcriptions while the app is in the background. This is an accelerator,
//  not a guarantee: iOS decides when (and whether) the task runs — typically
//  when the device is idle, often charging — and grants a window of minutes.
//  Whatever the window doesn't finish is checkpointed back to `.pending`, and
//  the foreground resume pass in `KurnApp` remains the reliable path.
//
//  Runs are skipped entirely when the pipeline uses FluidAudio CoreML stages:
//  compiling those models from the background fails outright ("could not
//  communicate with a helper application"), which would either fail the run or
//  silently degrade diarization quality.
//
//  This file holds every decision — what counts as interrupted work, whether
//  and how to submit, whether an opened window may run, and the resume pass
//  itself — so it is tested without `BGTaskScheduler`. The calls into
//  `BGTaskScheduler` live in `TranscriptionScheduler+BGTask.swift`.
//

import Foundation
import KurnCore
import SwiftData

#if canImport(BackgroundTasks)

enum TranscriptionScheduler {

    /// Must match `BGTaskSchedulerPermittedIdentifiers` in Info.plist.
    static let taskIdentifier = "ai.kurn.transcription.processing"

    /// What `scheduleIfWorkRemains` submits: one processing request, needing
    /// the network only when an eligible recording uses it.
    struct SubmissionPlan: Equatable {
        var pendingCount: Int
        var requiresNetworkConnectivity: Bool
    }

    /// Whether to submit a processing request, and with what requirements.
    /// `nil` when the pipeline cannot run in the background or nothing is
    /// waiting. Includes `.inProgress`: at the moment the app backgrounds, an
    /// active run hasn't been paused yet — it parks as `.pending` when its
    /// grace window expires a few seconds later.
    @MainActor
    static func submissionPlan(for transcription: TranscriptionCoordinator) -> SubmissionPlan? {
        let eligible = interruptedRecordings(context: transcription.modelContext)
            .map { transcription.route(for: $0) }
            .filter(\.canRunInBackground)
        guard !eligible.isEmpty else { return nil }
        return SubmissionPlan(
            pendingCount: eligible.count,
            requiresNetworkConnectivity: eligible.contains(where: \.requiresNetwork)
        )
    }

    /// What an opened processing window does first.
    enum WindowStart {
        /// The device is locked: the store and recordings are Data Protected
        /// and unreadable, which would turn every resume into a spurious
        /// failure. Try again in a later window.
        case deferWhileLocked
        /// Boot may still be `.waitingForProtectedData`/`.opening`/
        /// `.recoveryRequired` even with protected data available — nothing
        /// to resume against either way.
        case deferUntilStoreReady
        case run(TranscriptionCoordinator)
    }

    @MainActor
    static func windowStart(
        protectedDataAvailable: Bool,
        context: () -> TranscriptionCoordinator?
    ) -> WindowStart {
        guard protectedDataAvailable else { return .deferWhileLocked }
        guard let context = context() else { return .deferUntilStoreReady }
        return .run(context)
    }

    @MainActor
    static func pendingRecordings(context: ModelContext) -> [Recording] {
        let pendingRaw = TranscriptionStatus.pending.rawValue
        let readyRaw = RecordingCaptureState.ready.rawValue
        let descriptor = FetchDescriptor<Recording>(
            predicate: #Predicate {
                $0.transcriptionStatusRaw == pendingRaw && $0.captureStateRaw == readyRaw
            }
        )
        return ((try? context.fetch(descriptor)) ?? []).filter(\.isRecordedOnThisDevice)
    }

    @MainActor
    static func interruptedRecordings(context: ModelContext) -> [Recording] {
        let pendingRaw = TranscriptionStatus.pending.rawValue
        let inProgressRaw = TranscriptionStatus.inProgress.rawValue
        let readyRaw = RecordingCaptureState.ready.rawValue
        let descriptor = FetchDescriptor<Recording>(
            predicate: #Predicate {
                ($0.transcriptionStatusRaw == pendingRaw || $0.transcriptionStatusRaw == inProgressRaw)
                    && $0.captureStateRaw == readyRaw
            }
        )
        return ((try? context.fetch(descriptor)) ?? []).filter(\.isRecordedOnThisDevice)
    }

    /// Whether any configured stage needs on-device GPU/ANE work that the system
    /// does not allow a backgrounded app to do — CoreML model compilation for the
    /// FluidAudio stages, Metal command submission for whisper.cpp. Scheduling a
    /// `BGProcessingTask` for these would burn the window on a guaranteed failure.
    static func pipelineUsesCoreML(_ config: PipelineConfiguration) -> Bool {
        config.transcription == .fluidAudioParakeet
            || config.transcription == .whisperCpp
            || config.vad == .fluidAudio
            || config.diarization == .fluidAudio
            || config.languageDetection == .fluidAudioLID
    }
}

/// Drives a background-window resume pass on the app's own coordinator, and
/// lets the expiration handler reach it without capturing non-`Sendable`
/// state.
@MainActor
final class BackgroundTranscriptionRunner {
    static let shared = BackgroundTranscriptionRunner()
    private var transcription: TranscriptionCoordinator?
    /// Re-arms the scheduler while a backlog remains — the `BGTaskScheduler`
    /// submission in production, injected at construction like every other
    /// dependency so the pass is tested without one.
    private let reschedule: (TranscriptionCoordinator) -> Void

    init(
        reschedule: @escaping (TranscriptionCoordinator) -> Void = {
            TranscriptionScheduler.scheduleIfWorkRemains(for: $0)
        }
    ) {
        self.reschedule = reschedule
    }

    /// Resume every `.pending` recording, wait for the runs to finish (or be
    /// paused by `pause()`), re-arm the scheduler when a backlog remains, and
    /// return how many recordings are still pending.
    func run(_ coordinator: TranscriptionCoordinator) async -> Int {
        transcription = coordinator
        coordinator.resumePendingTranscriptions(inBackground: true)
        await coordinator.awaitActiveTranscriptions()
        transcription = nil

        let remaining = TranscriptionScheduler.pendingRecordings(context: coordinator.modelContext)
            .filter { coordinator.route(for: $0).canRunInBackground }.count
        if remaining > 0 {
            reschedule(coordinator)
        }
        return remaining
    }

    func pause() {
        transcription?.cancelAllTranscriptions()
    }
}
#endif
