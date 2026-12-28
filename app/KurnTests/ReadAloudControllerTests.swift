import Foundation
import KurnCore
import Testing
@testable import Kurn

@MainActor
struct ReadAloudControllerTests {
    @Test func recordingBlocksReadingBeforeTextValidationOrEngineCreation() throws {
        let controller = ReadAloudController(isRecordingActive: { true })
        // Even a regression falls through to the empty-text error, never the speech daemon.
        let item = ReadAloudItem(id: "test", ownerID: UUID(), title: "Summary", subtitle: "", spokenText: "")
        let defaults = try #require(UserDefaults(suiteName: "Reading-\(UUID())"))
        controller.start(item, settings: AppSettings(cloudStore: InMemoryCloudKeyValueStore(), defaults: defaults))
        #expect(controller.phase == .idle)
        guard case .audioError(let message) = controller.error(for: item.id) else {
            Issue.record("Expected the playback block reason on the requested item")
            return
        }
        #expect(message == PlaybackBlockReason.recordingInProgress.message)
        #expect(controller.error(for: "other") == nil)
    }

    private final class SilentReader: ReadAloudEngine {
        var recording = false
        var onChunkStarted: ((Int) -> Void)?
        var onFinished: (() -> Void)?
        var onFailed: ((AppError) -> Void)?
        func start(_ chunks: [String], at index: Int) { onChunkStarted?(index) }
        func pause() {}
        func resume() {}
        func stop() {}
    }

    @Test func stoppingAfterRecordingTakesOverLeavesSessionActive() async throws {
        let reader = SilentReader()
        var changes: [Bool] = []
        let controller = ReadAloudController(
            isRecordingActive: { reader.recording },
            buildEngine: { _, _, _ in reader },
            setSessionActive: { changes.append($0) }
        )
        let defaults = try #require(UserDefaults(suiteName: "Reading-\(UUID())"))
        let settings = AppSettings(cloudStore: InMemoryCloudKeyValueStore(), defaults: defaults)
        let item = ReadAloudItem(id: "test", ownerID: UUID(), title: "Summary", subtitle: "", spokenText: "Sample")
        func read() async throws {
            controller.start(item, settings: settings)
            for _ in 0..<100 where controller.phase == .preparing { await Task.yield() }
            try #require(controller.phase == .speaking)
        }
        try await read()
        reader.recording = true
        controller.stop()
        #expect(controller.phase == .idle)
        reader.recording = false
        // A new start waits for any queued deactivation.
        try await read()
        #expect(changes == [true, true])
        controller.stop()
        try await read()
        #expect(changes == [true, true, false, true])
        controller.stop(releasingAudioSession: false)
    }
}
