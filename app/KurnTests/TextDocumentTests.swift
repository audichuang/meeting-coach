//
//  TextDocumentTests.swift
//  KurnTests
//
//  Text, Markdown and pasted documents attached to a meeting, and the coach reading them.
//

import Foundation
import KurnCore
import SwiftData
import Testing
@testable import Kurn

/// Records every input and answers so that a card is always made.
private final class InputCapturingCoachLLM: CoachLLM, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String: String] = [:]
    var inputs: [String: String] { lock.withLock { recorded } }

    func call(model: String, instructions: String, input: String, tools: [CoachTool], force: String?) async throws -> CoachCallResult {
        let name = tools[0].name
        lock.withLock { recorded[force == "emit_suggestion" ? "ask" : name] = input }
        let args = switch name {
        case "judge": #"{"decision":"emit","reason":"r"}"#
        case "emit_wrapup": #"{"common_goal":"g","disagreements":"d","open_questions":"o","next_steps":"n","spoken_text":"s"}"#
        default: #"{"short_text":"t","reason":"r","evidence_start":0,"evidence_end":1,"category":"clarify"}"#
        }
        return CoachCallResult(calls: [CoachToolCall(name: name, arguments: Data(args.utf8))],
                               usage: CoachTokenUsage(input: 1, cached: 0, output: 1))
    }
}

@MainActor
struct TextDocumentTests {
    private func makeMeeting() throws -> (Meeting, ModelContext) {
        let context = ModelContext(TestModelContainer.make())
        return (try MeetingLibrary(context: context).createMeeting(title: "Planning"), context)
    }

    private func makeFile(_ name: String, _ data: Data) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    private func removeStoredFiles(of meeting: Meeting) {
        meeting.attachments.forEach { AttachmentFileStore.delete(fileName: $0.fileName) }
    }

    @Test func markdownIsAttachedWithItsTextAndKeepsItsExtension() async throws {
        let (meeting, context) = try makeMeeting()
        defer { removeStoredFiles(of: meeting) }
        let source = try makeFile("重點.md", Data("# 目標\n- 三月上線\n".utf8))

        let attachment = try await MeetingAttachmentImporter(context: context).importPDF(from: source, into: meeting)

        #expect(attachment.displayName == "重點.md")
        #expect(attachment.extractedText == "# 目標\n- 三月上線")
        #expect(attachment.fileName.hasSuffix(".md"))
        #expect(!attachment.detailsText.contains("·"))
    }

    @Test func big5TextIsDecoded() throws {
        let big5 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.big5.rawValue)))
        let text = "這是一份會議前的背景資料，請先確認專案的上線日期與負責人。"
        let source = try makeFile("a.txt", try #require(text.data(using: big5)))
        #expect(try TextDocumentReader.extract(from: source).text == text)
    }

    @Test func limitsAndUnreadableFilesAreReported() throws {
        let source = try makeFile("a.txt", Data("abcdef".utf8))
        let cut = try TextDocumentReader.extract(from: source, maxCharacters: 3)
        #expect(cut.text == "abc")
        #expect(cut.isTruncated)
        #expect(throws: PDFTextExtractor.Failure.tooLarge) { try TextDocumentReader.extract(from: source, maxFileBytes: 2) }
        #expect(throws: PDFTextExtractor.Failure.unreadable) {
            try TextDocumentReader.extract(from: source.deletingLastPathComponent().appendingPathComponent("missing.txt"))
        }
    }

    @Test func pastedTextIsNamedAfterItsFirstLine() async throws {
        let (meeting, context) = try makeMeeting()
        defer { removeStoredFiles(of: meeting) }
        let viewModel = MeetingAttachmentsViewModel()

        await viewModel.importPasted("  \n", into: meeting, context: context)
        #expect(meeting.attachments.isEmpty)
        await viewModel.importPasted("\n## 專案 A/B 重點\n內容", into: meeting, context: context)

        #expect(viewModel.error == nil)
        #expect(meeting.attachments.map(\.displayName) == ["專案 A B 重點.txt"])
        #expect(meeting.attachments.first?.extractedText?.contains("內容") == true)
    }

    @Test func everyCoachCallReadsDocumentsAddedMidMeeting() async throws {
        let (meeting, context) = try makeMeeting()
        let llm = InputCapturingCoachLLM()
        let coach = MeetingCoachSession(
            meeting: meeting, modelContext: context,
            configuration: MeetingCoachConfiguration(userName: "志明", budgetUSD: 10, backend: .test),
            llm: llm, elapsed: { 150 }
        )
        coach.begin(recordingID: UUID())
        context.insert(MeetingAttachment(meeting: meeting, fileName: "a.md", displayName: "重點.md", extractedText: "預算上限 80 萬"))

        coach.eventSink.yield(.final(LiveTranscriptSegment(start: 130, end: 150, text: "預算是一百萬嗎？", arrivedAt: 150)))
        for _ in 0..<200 where coach.ledgers.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        await coach.askForCard()
        await coach.requestWrapUp()

        #expect(Set(llm.inputs.keys) == ["judge", "emit_suggestion", "ask", "emit_wrapup"])
        for input in llm.inputs.values {
            #expect(input.hasPrefix("## 會前資料"))
            #expect(input.contains("預算上限 80 萬"))
            #expect(input.contains("預算是一百萬嗎？"))
        }
        await coach.finish(at: 160)
    }
}
