//
//  RecorderPhotoCaptureTests.swift
//  KurnTests
//
//  Exercises `RecorderViewModel.capturePhoto(jpegData:)` through the fake
//  capture engine and injected photo storage seams so the attach/reject/cleanup
//  paths are verified without camera hardware or touching Documents.
//

import Foundation
import KurnCore
import SwiftData
import Testing
@testable import Kurn

@MainActor
@Suite("RecorderViewModel photo capture")
struct RecorderPhotoCaptureTests {

    @MainActor
    private final class PhotoStorageSpy {
        struct WrittenPhoto {
            let data: Data
            let recordingID: UUID
            let fileName: String
        }

        var shouldFailWrite = false
        private(set) var written: [WrittenPhoto] = []
        private(set) var deleted: [String] = []

        func write(_ data: Data, recordingID: UUID) throws -> String {
            if shouldFailWrite {
                throw AppError.protectedStorageUnavailable("simulated disk failure")
            }
            let fileName = "\(recordingID.uuidString)_\(written.count + 1).jpg"
            written.append(WrittenPhoto(data: data, recordingID: recordingID, fileName: fileName))
            return fileName
        }

        func delete(_ fileName: String) {
            deleted.append(fileName)
        }
    }

    @MainActor
    private struct Harness {
        let container: ModelContainer
        let context: ModelContext
        let meeting: Meeting
        let viewModel: RecorderViewModel
        let recorder: AudioRecorderService
        let storage: PhotoStorageSpy
    }

    private func makeHarness() throws -> Harness {
        let container = TestModelContainer.make()
        let context = container.mainContext
        let meeting = Meeting(title: "Synthetic Meeting")
        context.insert(meeting)
        try context.save()

        let engine = FakeAudioCaptureEngine()
        let sink = FakeAudioSinkWriting()
        let recorder = AudioRecorderService(
            engine: engine,
            sink: sink,
            stallInterval: 3_600,
            microphonePermission: { true }
        )
        let storage = PhotoStorageSpy()
        let viewModel = RecorderViewModel(
            meeting: meeting,
            modelContext: context,
            defaultMode: .onDevice,
            options: RecorderOptions(alwaysUseBuiltInMic: true),
            recorder: recorder,
            fileFinalizer: StubRecordingFileFinalizer(
                result: FinalizedRecordingFile(duration: 4, fileSize: 2_048)
            ),
            lifecycleSaver: ScriptedRecordingLifecycleSaver(),
            photoWriter: { try storage.write($0, recordingID: $1) },
            photoDeleter: { storage.delete($0) }
        )
        return Harness(
            container: container,
            context: context,
            meeting: meeting,
            viewModel: viewModel,
            recorder: recorder,
            storage: storage
        )
    }

    @Test func capturePhotoReturnsFalseWhenIdleWithoutWriting() throws {
        let harness = try makeHarness()

        let attached = harness.viewModel.capturePhoto(jpegData: Data([0xFF, 0xD8, 0xFF]))

        #expect(!attached)
        #expect(harness.storage.written.isEmpty)
        #expect(harness.storage.deleted.isEmpty)
        #expect(harness.recorder.photos.isEmpty)
    }

    @Test func capturePhotoAttachesAndReturnsTrueWhileRecording() async throws {
        let harness = try makeHarness()
        defer { harness.viewModel.cancel() }
        await harness.viewModel.startRecording()

        let payload = Data([0xFF, 0xD8, 0xFF, 0xD9])
        let attached = harness.viewModel.capturePhoto(jpegData: payload)

        #expect(attached)
        #expect(harness.storage.written.count == 1)
        #expect(harness.storage.written.first?.data == payload)
        #expect(harness.storage.deleted.isEmpty)
        #expect(harness.recorder.photos.count == 1)
        #expect(harness.recorder.photos.first?.fileName == harness.storage.written.first?.fileName)
    }

    @Test func capturePhotoReturnsFalseAndDeletesOrphanFileWhenPaused() async throws {
        let harness = try makeHarness()
        defer { harness.viewModel.cancel() }
        await harness.viewModel.startRecording()
        harness.viewModel.togglePause()

        let attached = harness.viewModel.capturePhoto(jpegData: Data([0xFF, 0xD8, 0xFF]))

        #expect(!attached)
        #expect(harness.storage.written.count == 1)
        #expect(harness.storage.deleted == [harness.storage.written[0].fileName])
        #expect(harness.recorder.photos.isEmpty)
    }

    @Test func capturePhotoReturnsFalseWhenWriteFails() async throws {
        let harness = try makeHarness()
        defer { harness.viewModel.cancel() }
        harness.storage.shouldFailWrite = true
        await harness.viewModel.startRecording()

        let attached = harness.viewModel.capturePhoto(jpegData: Data([0xFF, 0xD8, 0xFF]))

        #expect(!attached)
        #expect(harness.storage.written.isEmpty)
        #expect(harness.storage.deleted.isEmpty)
        #expect(harness.recorder.photos.isEmpty)
    }
}
