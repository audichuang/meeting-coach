import Foundation
import KurnCore
import SwiftData
import Testing
@testable import Kurn

extension MeetingCoachSelfMarkTests {
    @Test func labelsAndSelfMarkActionAreHiddenWhenDiarizerIsUnavailable() async throws {
        let container = TestModelContainer.make()
        let context = container.mainContext
        let meeting = Meeting(title: "No Diarizer")
        context.insert(meeting)

        let session = MeetingCoachSession(
            meeting: meeting,
            modelContext: context,
            configuration: MeetingCoachConfiguration(userName: "", budgetUSD: 10, backend: .test),
            llm: RecordingCoachLLM(),
            speakerLookup: { _, _ in nil },
            elapsed: { 25 }
        )
        session.begin(recordingID: UUID())
        session.eventSink.yield(.final(LiveTranscriptSegment(start: 0, end: 20, text: "先對齊排程", arrivedAt: 20)))
        await waitUntil { session.segments.count == 1 }

        #expect(session.segments[0].speakerLabel == nil)
        let presentation = LiveTranscriptSegmentPresentation(
            segment: session.segments[0],
            selfSpeakerLabel: session.selfSpeakerLabel
        )
        #expect(presentation.badgeText == nil)
        #expect(!presentation.canMarkSelf)
        #expect(presentation.menuActionTitle == nil)
        await session.finish(at: 25)
    }

    @Test func suggestionPipelineRendersMarkedSpeakerAsUserAcrossGateCardAskAndWrapUp() async throws {
        let container = TestModelContainer.make()
        let context = container.mainContext
        let meeting = Meeting(title: "Pipeline Self Mark")
        context.insert(meeting)
        let llm = RecordingCoachLLM()

        let session = MeetingCoachSession(
            meeting: meeting,
            modelContext: context,
            configuration: MeetingCoachConfiguration(userName: "", budgetUSD: 10, backend: .test),
            llm: llm,
            speakerLookup: { start, _ in start < 140 ? "A" : "B" },
            elapsed: { 160 }
        )
        session.begin(recordingID: UUID())
        session.eventSink.yield(.final(LiveTranscriptSegment(start: 120, end: 140, text: "我建議先交付核心流程。", arrivedAt: 140)))
        await waitUntil { session.segments.count == 1 }
        session.markSelfSpeaker("A")

        session.eventSink.yield(.final(LiveTranscriptSegment(start: 140, end: 160, text: "那下週要一起上線嗎？", arrivedAt: 160)))
        await waitUntil { llm.calls.contains { $0.tool == "emit_suggestion" } }

        await session.askForCard()
        await session.requestWrapUp()
        await session.finish(at: 165)

        let judgeCall = try #require(llm.calls.first { $0.tool == "judge" })
        let cardCalls = llm.calls.filter { $0.tool == "emit_suggestion" }
        let wrapCall = try #require(llm.calls.first { $0.tool == "emit_wrapup" })

        #expect(cardCalls.count == 2)
        for call in [judgeCall, wrapCall] + cardCalls {
            #expect(call.input.contains("[120–140] 使用者: 我建議先交付核心流程。"))
            #expect(call.input.contains("[140–160] B: 那下週要一起上線嗎？"))
        }
        #expect(cardCalls[0].instructions.contains("使用者"))
        #expect(cardCalls[0].instructions.contains("不要重述使用者"))
    }

    @Test func refreshUnlabeledSegmentsBackfillsNilLabelsWithoutOverwritingExistingOnes() async throws {
        let container = TestModelContainer.make()
        let context = container.mainContext
        let meeting = Meeting(title: "Backfill")
        context.insert(meeting)

        let lock = NSLock()
        nonisolated(unsafe) var lookupResult: [TimeInterval: String] = [20: "B"]
        let session = MeetingCoachSession(
            meeting: meeting,
            modelContext: context,
            configuration: MeetingCoachConfiguration(userName: "", budgetUSD: 10, backend: .test),
            llm: RecordingCoachLLM(),
            speakerLookup: { start, _ in lock.withLock { lookupResult[start] } },
            elapsed: { 45 }
        )
        session.begin(recordingID: UUID())
        session.eventSink.yield(.final(LiveTranscriptSegment(start: 0, end: 20, text: "第一段", arrivedAt: 20)))
        session.eventSink.yield(.final(LiveTranscriptSegment(start: 20, end: 40, text: "第二段", arrivedAt: 40)))
        await waitUntil { session.segments.count == 2 }

        #expect(session.segments.map(\.speakerLabel) == [nil, "B"])

        lock.withLock {
            lookupResult[0] = "A"
            lookupResult[20] = "C" // must not overwrite existing "B"
        }
        session.refreshUnlabeledSegments()

        #expect(session.segments.map(\.speakerLabel) == ["A", "B"])
        let record = try #require(try context.fetch(FetchDescriptor<CoachRecord>()).first)
        #expect(record.segments.map(\.speakerLabel) == ["A", "B"])
        await session.finish(at: 45)
    }

    @Test func speakerModelInstalledStateDrivesCoachHint() async throws {
        // 1. Presentation of the hint above the live transcript.
        let hintWhenMissing = MeetingCoachSpeakerHintPresentation.hintText(
            isModelInstalled: false,
            hasLabeledSegments: false
        )
        #expect(hintWhenMissing == NSLocalizedString("coach.speaker.download_hint", comment: ""))
        #expect(MeetingCoachSpeakerHintPresentation.hintText(isModelInstalled: true, hasLabeledSegments: false) == nil)
        #expect(MeetingCoachSpeakerHintPresentation.hintText(isModelInstalled: false, hasLabeledSegments: true) == nil)

        let installedBytes: Int64 = 28_500_000

        // 2. ModelDownloadController + MeetingCoachSession react to download and delete.
        let suiteName = "MeetingCoachSelfMarkTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = AppSettings(cloudStore: InMemoryCloudKeyValueStore(), defaults: defaults)

        nonisolated(unsafe) var installed = false
        nonisolated(unsafe) var diskBytes: Int64 = 0
        nonisolated(unsafe) var downloadedSets: [ModelSet] = []
        nonisolated(unsafe) var deleted = false

        let controller = ModelDownloadController(
            downloader: { set, _, onProgress in
                downloadedSets.append(set)
                onProgress(ModelDownloadStatus(fractionCompleted: 0.5, phase: .downloading))
                installed = true
                diskBytes = installedBytes
                onProgress(ModelDownloadStatus(fractionCompleted: 1, phase: .compiling))
            },
            isStreamingDiarizationInstalled: { installed },
            streamingDiarizationSizeBytes: { diskBytes },
            deleteStreamingDiarizationFiles: {
                deleted = true
                installed = false
                diskBytes = 0
            }
        )

        let container = TestModelContainer.make()
        let context = container.mainContext
        let meeting = Meeting(title: "Hint Toggle")
        context.insert(meeting)
        let session = MeetingCoachSession(
            meeting: meeting,
            modelContext: context,
            configuration: MeetingCoachConfiguration(userName: "", budgetUSD: 10, backend: .test),
            llm: RecordingCoachLLM(),
            isSpeakerModelInstalled: { installed },
            elapsed: { 0 }
        )

        #expect(!controller.isStreamingDiarizationReady)
        #expect(controller.streamingDiarizationBytes == 0)
        #expect(!session.isSpeakerModelInstalled)

        controller.requestStreamingDiarizationDownload()
        #expect(controller.showingStreamingDiarizationConsent)
        controller.confirmStreamingDiarization(settings: settings)
        await controller.activeDownloadTask?.value

        #expect(downloadedSets == [.streamingDiarization])
        #expect(controller.isStreamingDiarizationReady)
        #expect(controller.streamingDiarizationBytes == installedBytes)
        session.refreshSpeakerModelAvailability()
        #expect(session.isSpeakerModelInstalled)

        controller.requestDeleteStreamingDiarization()
        #expect(controller.showingStreamingDiarizationDeleteConfirm)
        await controller.confirmDeleteStreamingDiarization(settings: settings)

        #expect(deleted)
        #expect(!controller.isStreamingDiarizationReady)
        #expect(controller.streamingDiarizationBytes == 0)
        session.refreshSpeakerModelAvailability()
        #expect(!session.isSpeakerModelInstalled)
    }
}
