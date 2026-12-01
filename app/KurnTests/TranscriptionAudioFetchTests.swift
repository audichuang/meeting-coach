import Foundation
import KurnCore
import SwiftData
import Testing
@testable import Kurn

extension RecordingsDirectorySuite {
@MainActor
struct TranscriptionAudioFetchTests {
    @MainActor
    private final class Harness {
        let container = TestModelContainer.make()
        let remote = FakeLibraryFileRemote()
        let engines = FakeEngines(regions: [
            SpeechRegion(start: 0.2, end: 1.2), SpeechRegion(start: 1.8, end: 2.8)
        ])
        let defaults = UserDefaults(suiteName: "TranscriptionAudioFetchTests-\(UUID())")!
        let meeting = Meeting(title: "Sample")
        let coordinator: TranscriptionCoordinator
        let sync: LibraryFileSync

        init() {
            sync = LibraryFileSync(
                remote: remote, defaults: defaults,
                path: { .init(isExpensive: false, isConstrained: false) },
                checkSpace: { _ in }
            )
            coordinator = TranscriptionCoordinator(
                modelContext: container.mainContext,
                transcriptionService: TranscriptionService(engines: engines.catalog),
                prepareAudio: { [sync] in try await RecordingAudioFetch.ensureLocal($0, fileSync: sync) }
            )
            container.mainContext.insert(meeting)
        }

        func recording() throws -> Recording {
            let recording = Recording(
                meeting: meeting, fileName: "\(UUID()).wav", duration: 3
            )
            container.mainContext.insert(recording)
            try container.mainContext.save()
            return recording
        }

        func seedRemoteAudio(_ recording: Recording) throws {
            let fixture = try AudioFixtures.wav(segments: [(220, 3)])
            defer { try? FileManager.default.removeItem(at: fixture) }
            remote.seed(recording.fileName, try Data(contentsOf: fixture))
        }
    }

    private var config: PipelineConfiguration {
        var config = PipelineConfiguration()
        config.preprocessing = .none
        config.transcription = .whisperAPI
        config.cloudTranscriptionConsented = true
        config.diarization = .heuristic
        return config
    }

    @Test func manualStartFetchesBeforeThePipelineAndSkipsTheFetchOnceLocal() async throws {
        let harness = Harness()
        let recording = try harness.recording()
        defer { AudioFileStore.delete(fileName: recording.fileName) }
        try harness.seedRemoteAudio(recording)
        harness.remote.beforeDownload = { [engines = harness.engines] in
            #expect(engines.transcriber.requests.isEmpty)
        }

        #expect(!FileManager.default.fileExists(atPath: recording.fileURL.path))
        let task = try #require(harness.coordinator.startTranscription(recording, language: .english, config: config))
        await task.value
        #expect(harness.remote.calls == ["download"])
        #expect(recording.transcriptionStatus == .done)
        #expect(harness.engines.transcriber.requests.count == 1)

        let retry = try #require(harness.coordinator.startTranscription(recording, language: .english, config: config))
        await retry.value
        #expect(harness.remote.calls == ["download"])
        #expect(harness.engines.transcriber.requests.count == 2)
    }

    @Test func retranscribeAllFetchesEachRecording() async throws {
        let harness = Harness()
        let first = try harness.recording()
        let second = try harness.recording()
        defer {
            AudioFileStore.delete(fileName: first.fileName)
            AudioFileStore.delete(fileName: second.fileName)
        }
        try harness.seedRemoteAudio(first)
        try harness.seedRemoteAudio(second)

        await harness.coordinator.retranscribeAll(harness.meeting, language: .english, config: config)

        #expect(harness.remote.calls == ["download", "download"])
        #expect(first.transcriptionStatus == .done)
        #expect(second.transcriptionStatus == .done)
        #expect(harness.engines.transcriber.requests.count == 2)
    }

    @Test func unavailableAudioNeverRunsThePipelineAndRetryFetchesAgain() async throws {
        let harness = Harness()
        let recording = try harness.recording()
        defer { AudioFileStore.delete(fileName: recording.fileName) }
        let task = try #require(harness.coordinator.startTranscription(recording, language: .english, config: config))
        await task.value

        #expect(harness.engines.transcriber.requests.isEmpty)
        #expect(recording.transcriptionStatus == .none)
        guard case .audioError(let message) = harness.coordinator.transcriptionError(for: recording) else {
            Issue.record("missing audio must be reported for this recording")
            return
        }
        #expect(message == NSLocalizedString("detail.audio_not_uploaded", comment: ""))

        try harness.seedRemoteAudio(recording)
        let retry = try #require(harness.coordinator.startTranscription(recording, language: .english, config: config))
        await retry.value
        #expect(harness.remote.calls == ["download", "download"])
        #expect(recording.transcriptionStatus == .done)
        #expect(harness.coordinator.transcriptionError(for: recording) == nil)
    }

    @Test(arguments: [false, true])
    func cancellingPreflightDoesNotWaitForOrCancelTheSharedDownload(stop: Bool) async throws {
        let harness = Harness()
        let recording = try harness.recording()
        recording.transcriptionStatus = .done
        try harness.container.mainContext.save()
        defer { AudioFileStore.delete(fileName: recording.fileName) }
        try harness.seedRemoteAudio(recording)
        let item = RecordingAudioFetch.item(for: recording)
        let (started, entered) = AsyncStream<Void>.makeStream()
        let (release, resume) = AsyncStream<Void>.makeStream()
        harness.remote.beforeDownload = {
            entered.finish()
            for await _ in release {}
        }

        let task = try #require(harness.coordinator.startTranscription(recording, language: .english, config: config))
        for await _ in started {}
        #expect(recording.transcriptionStatus == .done)
        let otherConsumer = Task { try await harness.sync.fetchNow(item) }
        if stop {
            harness.coordinator.stopTranscription(recording)
        } else {
            harness.coordinator.cancelTranscription(recording)
        }
        // The mock remote is still blocked. Waiting here would deadlock if
        // cancellation waited for the shared transfer to finish.
        await task.value

        #expect(harness.engines.transcriber.requests.isEmpty)
        #expect(recording.transcriptionStatus == .done)
        #expect(harness.coordinator.transcriptionError(for: recording) == nil)
        #expect(!harness.coordinator.isTranscribing(recording))
        #expect(!FileManager.default.fileExists(atPath: recording.fileURL.path))
        resume.finish()
        #expect(try await otherConsumer.value)
        #expect(harness.remote.calls == ["download"])
        #expect(FileManager.default.fileExists(atPath: recording.fileURL.path))
    }

    @Test func blockedTransferReportsItsPolicyAndLeavesThePipelineIdle() async throws {
        let harness = Harness()
        let recording = try harness.recording()
        recording.transcriptionStatus = .done
        recording.transcriptionMode = .onDevice
        try harness.container.mainContext.save()
        harness.sync.accountAvailable = false

        let task = try #require(harness.coordinator.startTranscription(recording, language: .english, config: config))
        await task.value
        #expect(harness.remote.calls.isEmpty)
        #expect(harness.engines.transcriber.requests.isEmpty)
        #expect(recording.transcriptionStatus == .done)
        #expect(recording.transcriptionMode == .onDevice)
        let persisted = try #require(ModelContext(harness.container).fetch(FetchDescriptor<Recording>()).first)
        #expect(persisted.transcriptionStatus == .done)
        #expect(persisted.transcriptionMode == .onDevice)
        guard case .audioError(let message) = harness.coordinator.transcriptionError(for: recording) else {
            Issue.record("the transfer's reason must be reported")
            return
        }
        #expect(message == NSLocalizedString("sync.file.account", comment: ""))
    }
    @Test func thrownFetchErrorLeavesCompletedStatusIntact() async throws {
        let harness = Harness()
        let recording = try harness.recording()
        recording.transcriptionStatus = .done
        try harness.container.mainContext.save()
        harness.remote.downloadErrors = [CocoaError(.fileReadNoPermission)]

        let task = try #require(harness.coordinator.startTranscription(recording, language: .english, config: config))
        await task.value

        #expect(recording.transcriptionStatus == .done)
        #expect(harness.coordinator.transcriptionError(for: recording) != nil)
        #expect(harness.engines.transcriber.requests.isEmpty)
    }

    @Test func fetchErrorUsesTheFileIdentityCapturedBeforeSuspending() async throws {
        let harness = Harness()
        let recording = try harness.recording()
        let originalName = recording.fileName
        harness.remote.downloadErrors = [URLError(.timedOut)]
        harness.remote.beforeDownload = { recording.fileName = "\(UUID()).wav" }

        do {
            try await RecordingAudioFetch.ensureLocal(recording, fileSync: harness.sync)
            Issue.record("expected the deferred transfer error")
        } catch let error as AppError {
            guard case .audioError(let message) = error else {
                Issue.record("expected the transfer state message")
                return
            }
            #expect(harness.sync.states[originalName] == .waitingToRetry)
            #expect(message == NSLocalizedString("sync.file.deferred", comment: ""))
        }
    }

    @Test func pipelineUsesTheFileIdentityCapturedBeforeFetching() async throws {
        let harness = Harness()
        let recording = try harness.recording()
        let originalName = recording.fileName
        defer { AudioFileStore.delete(fileName: originalName) }
        try harness.seedRemoteAudio(recording)
        harness.remote.beforeDownload = { recording.fileName = "\(UUID()).wav" }

        let task = try #require(harness.coordinator.startTranscription(recording, language: .english, config: config))
        await task.value

        #expect(recording.transcriptionStatus == .done)
        #expect(harness.engines.transcriber.requests.first?.url == AudioFileStore.resolveURL(fileName: originalName))
    }

}
}
