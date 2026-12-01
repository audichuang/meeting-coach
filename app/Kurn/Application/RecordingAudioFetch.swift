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
        let item = item(for: recording)
        guard let fileSync,
              !FileManager.default.fileExists(atPath: AudioFileStore.resolveURL(fileName: item.fileName).path) else { return }
        try Task.checkCancellation()

        // AsyncStream ends the caller's wait on cancellation, while the
        // unstructured producer and any other consumers keep the shared transfer.
        let (results, continuation) = AsyncStream<Result<Bool, Error>>.makeStream()
        Task {
            do {
                continuation.yield(.success(try await fileSync.fetchNow(item)))
            } catch {
                continuation.yield(.failure(error))
            }
            continuation.finish()
        }
        var iterator = results.makeAsyncIterator()
        guard let result = await iterator.next(), !Task.isCancelled else { throw CancellationError() }
        guard try result.get() else {
            throw unavailableError(state: fileSync.states[item.fileName])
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
