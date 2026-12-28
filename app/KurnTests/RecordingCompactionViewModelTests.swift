//
//  RecordingCompactionViewModelTests.swift
//  KurnTests
//
//  `RecordingCompactionViewModel` over an in-memory store. Only the
//  bookkeeping is exercised here — which recordings count as candidates, the
//  largest-meetings breakdown, and how a run settles — with candidate files
//  that are absent on disk, so the compactor leaves them alone without ever
//  decoding AAC (which the simulator does unreliably). The re-encode itself is
//  `RecordingCompactorTests`' job.
//

import Foundation
import KurnCore
import SwiftData
import Testing
@testable import Kurn

@MainActor
struct RecordingCompactionViewModelTests {

    private static let target = AudioQuality.standard.bitRate
    /// A minute at four times the target rate: comfortably worth compacting.
    private static let fatSize = Int64(60 * Double(target) / 8 * 4)

    @discardableResult
    private static func recording(
        _ meeting: Meeting,
        in context: ModelContext,
        fileSize: Int64 = fatSize,
        status: TranscriptionStatus = .done,
        captureState: RecordingCaptureState = .ready
    ) -> Recording {
        let recording = Recording(
            meeting: meeting,
            fileName: "absent-\(UUID().uuidString).m4a",
            duration: 60,
            transcriptionStatus: status,
            captureState: captureState,
            fileSize: fileSize
        )
        context.insert(recording)
        return recording
    }

    private static func meeting(_ title: String, in context: ModelContext) -> Meeting {
        let meeting = Meeting(title: title)
        context.insert(meeting)
        return meeting
    }

    @Test func compactionRemeasuresTheCurrentRowForThatFileName() async throws {
        let context = ModelContext(TestModelContainer.make())
        let meeting = Self.meeting("Test", in: context)
        let original = Self.recording(meeting, in: context)
        try context.save()
        let model = RecordingCompactionViewModel(
            modelContext: context,
            isRecordingActive: { false },
            compactFile: { _, name in
                context.delete(original)
                try context.save()
                let replacement = Self.recording(meeting, in: context)
                replacement.fileName = name
                try context.save()
                return 0
            }
        )
        await model.start(targetBitRate: Self.target)?.value
        let rows = try context.fetch(FetchDescriptor<Recording>())
        #expect(rows.count == 1)
        #expect(rows.first?.fileSize == 0)
    }

    @Test func refreshCountsOnlyFinishedReadyAndOversizedRecordings() throws {
        let context = ModelContext(TestModelContainer.make())
        let meeting = Self.meeting("Planning", in: context)
        Self.recording(meeting, in: context)
        Self.recording(meeting, in: context, status: .pending)
        Self.recording(meeting, in: context, captureState: .recoveryNeeded)
        Self.recording(meeting, in: context, fileSize: Int64(60 * Double(Self.target) / 8))
        try context.save()
        let viewModel = RecordingCompactionViewModel(modelContext: context)

        viewModel.refresh(targetBitRate: Self.target)

        #expect(viewModel.candidateCount == 1)
        #expect(viewModel.estimatedSavings > 0)
        #expect(!viewModel.isRunning)
    }

    @Test func onlyUploadsAtRiskAreExcludedFromCompaction() {
        let context = ModelContext(TestModelContainer.make())
        let recording = Self.recording(Self.meeting("Sample", in: context), in: context)
        let defaults = UserDefaults(suiteName: "Compaction-\(UUID())")!
        let sync = LibraryFileSync(remote: FakeLibraryFileRemote(), defaults: defaults)
        let model = RecordingCompactionViewModel(modelContext: context, fileSync: sync)
        model.refresh(targetBitRate: Self.target)
        #expect(model.candidateCount == 1)
        // Reopen with an unconfirmed write from a previous process.
        defaults.set([recording.fileName], forKey: "librarySync.uncertainUploads")
        model.refresh(targetBitRate: Self.target)
        #expect(model.candidateCount == 0)
    }

    @Test func largestMeetingsSumsPerMeetingAndSkipsUnmeasuredFiles() {
        let context = ModelContext(TestModelContainer.make())
        let big = Self.meeting("Big", in: context)
        let small = Self.meeting("Small", in: context)
        let unmeasured = Self.meeting("Unmeasured", in: context)
        let recordings = [
            Self.recording(big, in: context, fileSize: 300),
            Self.recording(big, in: context, fileSize: 200),
            Self.recording(small, in: context, fileSize: 400),
            Self.recording(unmeasured, in: context, fileSize: 0)
        ]

        let usage = RecordingCompactionViewModel.largestMeetings(from: recordings, limit: 8)
        #expect(usage.map(\.title) == ["Big", "Small"])
        #expect(usage.first?.bytes == 500)
        #expect(usage.first?.duration == 120)

        let capped = RecordingCompactionViewModel.largestMeetings(from: recordings, limit: 1)
        #expect(capped.map(\.title) == ["Big"])
    }

    @Test func startChecksForAnActiveRecordingAtEachAttempt() async throws {
        let context = ModelContext(TestModelContainer.make())
        @MainActor final class Session {
            var isActive = true
        }
        let session = Session()
        let viewModel = RecordingCompactionViewModel(modelContext: context, isRecordingActive: { session.isActive })

        #expect(viewModel.start(targetBitRate: Self.target) == nil)
        #expect(!viewModel.isRunning)
        #expect(viewModel.completedSavings == nil)

        session.isActive = false
        let task = try #require(viewModel.start(targetBitRate: Self.target))
        await task.value
        #expect(viewModel.completedSavings == 0)
    }

    @Test func aRunWithNoCandidatesFinishesWithZeroSavings() async throws {
        let context = ModelContext(TestModelContainer.make())
        let viewModel = RecordingCompactionViewModel(modelContext: context, isRecordingActive: { false })

        let task = try #require(viewModel.start(targetBitRate: Self.target))
        #expect(viewModel.isRunning)
        await task.value

        #expect(viewModel.completedSavings == 0)
        #expect(viewModel.error == nil)
    }

    @Test func aRunOverAbsentFilesReclaimsNothingAndRemeasuresThem() async throws {
        let context = ModelContext(TestModelContainer.make())
        let meeting = Self.meeting("Planning", in: context)
        let first = Self.recording(meeting, in: context)
        let second = Self.recording(meeting, in: context)
        try context.save()
        let viewModel = RecordingCompactionViewModel(modelContext: context, isRecordingActive: { false })

        let task = try #require(viewModel.start(targetBitRate: Self.target))
        #expect(viewModel.start(targetBitRate: Self.target) == nil)
        await task.value

        #expect(viewModel.completedSavings == 0)
        #expect(viewModel.error == nil)
        #expect(first.fileSize == 0)
        #expect(second.fileSize == 0)
        #expect(viewModel.candidateCount == 0)
        #expect(viewModel.progress == nil)
    }

    @Test func progressIdentifiesEachFileBeforeItsEncodingCompletes() async throws {
        let context = ModelContext(TestModelContainer.make())
        let meeting = Self.meeting("Sample", in: context)
        Self.recording(meeting, in: context)
        Self.recording(meeting, in: context)
        try context.save()

        weak var observedModel: RecordingCompactionViewModel?
        var observedProgress: [RecordingCompactionViewModel.FileProgress] = []
        var observedLabels: [String] = []
        let viewModel = RecordingCompactionViewModel(modelContext: context, isRecordingActive: { false }, compactFile: { _, _ in
            await Task.yield()
            #expect(observedModel?.isRunning == true)
            if let progress = observedModel?.progress {
                observedProgress.append(progress)
            }
            if let label = observedModel?.progressLabel {
                observedLabels.append(label)
            }
            return 0
        })
        observedModel = viewModel
        let task = try #require(viewModel.start(targetBitRate: Self.target))
        #expect(viewModel.progressLabel == NSLocalizedString("settings.compact.running", comment: ""))
        await task.value

        #expect(observedProgress == [.init(current: 1, total: 2), .init(current: 2, total: 2)])
        let format = NSLocalizedString("settings.compact.current_recording", comment: "")
        #expect(observedLabels == [String(format: format, 1, 2), String(format: format, 2, 2)])
        #expect(!viewModel.isRunning)
        #expect(viewModel.progress == nil)
    }

    @Test func cancellingStopsTheRun() async throws {
        let context = ModelContext(TestModelContainer.make())
        let meeting = Self.meeting("Planning", in: context)
        Self.recording(meeting, in: context)
        try context.save()
        let viewModel = RecordingCompactionViewModel(modelContext: context, isRecordingActive: { false })

        viewModel.cancel()
        let task = try #require(viewModel.start(targetBitRate: Self.target))
        viewModel.cancel()
        await task.value

        #expect(!viewModel.isRunning)
        #expect(viewModel.error == nil)
    }
}
