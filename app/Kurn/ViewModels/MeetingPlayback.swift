import Foundation
import KurnCore
import Observation

@MainActor
@Observable
final class MeetingPlayback {
    struct PlaybackFailure: Equatable {
        let recordingID: UUID
        let message: String
    }

    let player: AudioPlayerService
    let enhancement: PlaybackEnhancementViewModel
    private let settings: AppSettings
    private let isRecording: () -> Bool
    private let fetchAudio: (@MainActor (Recording) async throws -> Void)?
    private(set) var fetchingAudioFor: UUID?
    private(set) var blockedNoticeID: UUID?
    var failure: PlaybackFailure?
    @ObservationIgnored private var pending: (id: UUID, task: Task<Void, Never>)?

    init(
        settings: AppSettings,
        enhancement: PlaybackEnhancementViewModel,
        player: AudioPlayerService = AudioPlayerService(),
        isRecording: @escaping () -> Bool,
        fetchAudio: (@MainActor (Recording) async throws -> Void)? = nil
    ) {
        self.settings = settings
        self.enhancement = enhancement
        self.player = player
        self.isRecording = isRecording
        self.fetchAudio = fetchAudio
    }

    @discardableResult
    func toggle(_ recording: Recording) -> Task<Void, Never>? {
        if player.loadedFileName == recording.fileName, player.isPlaying {
            player.pause()
            return nil
        }
        return play(recording, from: nil)
    }

    @discardableResult
    func seek(_ recording: Recording, to time: TimeInterval) -> Task<Void, Never>? {
        play(recording, from: time)
    }

    private func play(_ recording: Recording, from time: TimeInterval?) -> Task<Void, Never>? {
        guard recording.isReadyForConsumption, !blockedByRecording() else { return nil }
        let id = recording.id
        if player.loadedFileName == recording.fileName {
            if pending?.id != id { cancelPending() }
            playLoaded(id, from: time)
            return nil
        }
        guard fetchingAudioFor == nil, !enhancement.isEnhancing(recording) else { return nil }
        failure = nil
        pending?.task.cancel()
        let task = Task {
            guard !Task.isCancelled else { return }
            defer { if !Task.isCancelled { pending = nil } }
            do {
                if let fetchAudio, !FileManager.default.fileExists(atPath: recording.fileURL.path) {
                    fetchingAudioFor = id
                    defer { if !Task.isCancelled { fetchingAudioFor = nil } }
                    try await fetchAudio(recording)
                }
                guard !Task.isCancelled, !blockedByRecording() else { return }
                try await player.load(
                    fileName: recording.fileName,
                    recordingID: id,
                    title: recording.meeting?.title,
                    subtitle: recording.recordedAt.formatted(date: .abbreviated, time: .shortened),
                    enhanced: settings.playbackEnhancementEnabled && enhancement.hasEnhancedAudio(recording)
                )
                guard !Task.isCancelled, !blockedByRecording() else { return }
                playLoaded(id, from: time)
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                failure = PlaybackFailure(recordingID: id, message: error.localizedDescription)
            }
        }
        pending = (id, task)
        return task
    }

    private func playLoaded(_ id: UUID, from time: TimeInterval?) {
        failure = nil
        if let time { player.seek(to: time) }
        guard player.play() else {
            // Unload so the mini player can show retry and reload the saved position.
            player.stop()
            failure = PlaybackFailure(recordingID: id, message: NSLocalizedString(
                "player.play_failed", comment: "Playback could not start"
            ))
            return
        }
    }

    private func cancelPending() {
        pending?.task.cancel()
        pending = nil
        fetchingAudioFor = nil
    }

    func stop(for recording: Recording? = nil) {
        let matchesPending = recording == nil || pending?.id == recording?.id
        if matchesPending { cancelPending() }
        if recording == nil || player.loadedFileName == recording?.fileName || (matchesPending && player.loadedFileName == nil) {
            player.stop()
        }
        if recording == nil || failure?.recordingID == recording?.id { failure = nil }
    }

    private func blockedByRecording() -> Bool {
        guard PlaybackTransport.blockReason(
            sessionActive: isRecording(),
            routerHasActiveSession: RecordingCommandRouter.shared.hasActiveSession
        ) != nil else { return false }
        blockedNoticeID = UUID()
        return true
    }

    func dismissNoticeAfterDelay(_ id: UUID) async {
        try? await Task.sleep(for: .seconds(3))
        if !Task.isCancelled, blockedNoticeID == id { blockedNoticeID = nil }
    }

    func toggleEnhancement(_ recording: Recording) {
        guard recording.isReadyForConsumption else { return }
        let enhanced = !player.isPlayingEnhanced
        settings.playbackEnhancementEnabled = enhanced
        enhancement.setSwapFailed(false, for: recording)
        if enhanced {
            enhancement.ensureEnhancedAudio(for: recording) { [weak self] in
                self?.applyEnhancement(true, to: recording)
            }
        } else {
            applyEnhancement(false, to: recording)
        }
    }

    private func applyEnhancement(_ enhanced: Bool, to recording: Recording) {
        guard !blockedByRecording() else { return }
        Task {
            do {
                try await player.reload(enhanced: enhanced, ifLoaded: recording.fileName)
            } catch is CancellationError {
                // A newer load or stop took precedence.
            } catch {
                settings.playbackEnhancementEnabled = player.isPlayingEnhanced
                enhancement.setSwapFailed(true, for: recording)
            }
        }
    }
}
