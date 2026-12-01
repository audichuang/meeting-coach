import Foundation
import KurnCore

/// A synced recording's metadata can arrive before its audio. Resolve that
/// gap before a consumer opens the file, using the same transfer policy as playback.
@MainActor
enum RecordingAudioFetch {
    static func item(for recording: Recording) -> LibraryFileSync.Item {
        .init(kind: .recording, fileName: recording.fileName, isReady: recording.isReadyForConsumption)
    }

    static func ensureLocal(_ recording: Recording, fileSync: LibraryFileSync?) async throws {
        guard let fileSync, !FileManager.default.fileExists(atPath: recording.fileURL.path) else { return }
        let fetched: Bool
        do {
            fetched = try await fileSync.fetchNow(item(for: recording))
        } catch {
            try Task.checkCancellation()
            throw error
        }
        // The transfer may be shared with background sync. Cancelling the
        // transcription must not turn a late missing-file result into a failure.
        try Task.checkCancellation()
        guard fetched else {
            throw unavailableError(state: fileSync.states[recording.fileName])
        }
    }

    static func unavailableError(state: LibraryFileState?) -> AppError {
        let message = state == .notOnThisDevice ? nil : state?.message
        return .audioError(message ?? NSLocalizedString(
            "detail.audio_not_uploaded",
            comment: "The recording is still being uploaded from the device that made it"
        ))
    }
}
