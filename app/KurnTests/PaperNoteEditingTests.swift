//
//  PaperNoteEditingTests.swift
//  KurnTests
//
//  Handwriting outside a recording: editing a saved page keeps its recording
//  link and time anchors and adds none; a new page saves with no recording;
//  tapping ink maps to the recording offset by stroke creation date; pages
//  export to PDF and delete through MeetingLibrary.
//

import CoreGraphics
import Foundation
import PDFKit
import PencilKit
import SwiftData
import Testing
@testable import Kurn

@MainActor
struct PaperNoteEditingTests {

    private let base = Date(timeIntervalSince1970: 1_760_000_000)

    private func stroke(y: CGFloat, writtenAt date: Date) -> PKStroke {
        let points = [
            PKStrokePoint(location: CGPoint(x: 96, y: y), timeOffset: 0, size: CGSize(width: 4, height: 4),
                          opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2),
            PKStrokePoint(location: CGPoint(x: 300, y: y + 20), timeOffset: 0.1, size: CGSize(width: 4, height: 4),
                          opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
        ]
        return PKStroke(ink: PKInk(.pen, color: .black), path: PKStrokePath(controlPoints: points, creationDate: date))
    }

    @Test func editingASavedPageKeepsItsAnchorsAndAddsNone() async throws {
        let container = TestModelContainer.make()
        let context = container.mainContext
        let meeting = Meeting(title: "Edit after")
        context.insert(meeting)
        let recordingID = UUID()
        let anchors = [PaperStrokeAnchor(strokeCount: 1, recordingOffset: 42, recordedAt: base.addingTimeInterval(2))]
        let first = PKDrawing(strokes: [stroke(y: 120, writtenAt: base)])
        let note = PaperNote(meeting: meeting, recordingID: recordingID, drawingData: first.dataRepresentation(), anchors: anchors)
        context.insert(note)
        try context.save()

        let session = PaperNoteSession(editing: note, meeting: meeting, modelContext: context)
        #expect(session.drawing.strokes.count == 1)
        session.drawingDidChange(PKDrawing(strokes: first.strokes + [stroke(y: 300, writtenAt: base.addingTimeInterval(600))]))
        #expect(await session.finish())

        let notes = try context.fetch(FetchDescriptor<PaperNote>())
        #expect(notes.count == 1)
        #expect(note.strokeCount == 2)
        #expect(note.recordingID == recordingID)
        #expect(note.anchors == anchors)
    }

    @Test func aNewPageSavesWithoutARecording() async throws {
        let container = TestModelContainer.make()
        let context = container.mainContext
        let meeting = Meeting(title: "Agenda")
        context.insert(meeting)
        try context.save()

        let session = PaperNoteSession(editing: nil, meeting: meeting, modelContext: context)
        session.drawingDidChange(PKDrawing(strokes: [stroke(y: 120, writtenAt: base)]))
        #expect(await session.finish())

        let saved = try #require(try context.fetch(FetchDescriptor<PaperNote>()).first)
        #expect(saved.recordingID == nil)
        #expect(saved.meeting?.id == meeting.id)
        #expect(saved.strokeCount == 1)
        #expect(saved.anchors.isEmpty)
    }

    @Test func anOpenedPageWithNothingDrawnSavesNothing() async throws {
        let container = TestModelContainer.make()
        let context = container.mainContext
        let meeting = Meeting(title: "Empty")
        context.insert(meeting)
        try context.save()

        let session = PaperNoteSession(editing: nil, meeting: meeting, modelContext: context)
        #expect(await session.finish())
        #expect(try context.fetch(FetchDescriptor<PaperNote>()).isEmpty)
    }

    @Test func creationDateSurvivesSaving() throws {
        let written = base.addingTimeInterval(123)
        let data = PKDrawing(strokes: [stroke(y: 120, writtenAt: written)]).dataRepresentation()
        let decoded = try PKDrawing(data: data)
        let restored = try #require(decoded.strokes.first?.path.creationDate)
        #expect(abs(restored.timeIntervalSince(written)) < 0.01)
    }

    @Test func tappingInkFindsTheBatchItWasSavedIn() {
        let anchors = [
            PaperStrokeAnchor(strokeCount: 1, recordingOffset: 30, recordedAt: base.addingTimeInterval(3)),
            PaperStrokeAnchor(strokeCount: 2, recordingOffset: 95, recordedAt: base.addingTimeInterval(70))
        ]
        let drawing = PKDrawing(strokes: [
            stroke(y: 100, writtenAt: base.addingTimeInterval(1)),
            stroke(y: 400, writtenAt: base.addingTimeInterval(66)),
            stroke(y: 700, writtenAt: base.addingTimeInterval(900)) // after the recording
        ])
        #expect(PaperNoteSeek.recordingOffset(at: CGPoint(x: 200, y: 110), in: drawing, anchors: anchors) == 30)
        #expect(PaperNoteSeek.recordingOffset(at: CGPoint(x: 200, y: 410), in: drawing, anchors: anchors) == 95)
        #expect(PaperNoteSeek.recordingOffset(at: CGPoint(x: 200, y: 710), in: drawing, anchors: anchors) == nil)
        #expect(PaperNoteSeek.recordingOffset(at: CGPoint(x: 600, y: 250), in: drawing, anchors: anchors) == nil)
        #expect(PaperNoteSeek.recordingOffset(at: CGPoint(x: 200, y: 110), in: drawing, anchors: []) == nil)
    }

    @Test func pdfHasOnePagePerPaperHeightSlice() throws {
        let width: CGFloat = 744
        let pageHeight = (width * PaperNotePDF.pageAspect).rounded()
        #expect(PaperNotePDF.pageRects(drawingBounds: .null, pageWidth: width).count == 1)
        #expect(PaperNotePDF.pageRects(drawingBounds: CGRect(x: 0, y: 0, width: 10, height: pageHeight - 1), pageWidth: width).count == 1)
        #expect(PaperNotePDF.pageRects(drawingBounds: CGRect(x: 0, y: 0, width: 10, height: pageHeight * 2.5), pageWidth: width).count == 3)

        let tall = PKDrawing(strokes: [stroke(y: 100, writtenAt: base), stroke(y: pageHeight + 100, writtenAt: base)])
        let short = PKDrawing(strokes: [stroke(y: 100, writtenAt: base)])
        let data = PaperNotePDF.render([(tall, width), (short, width)])
        let document = try #require(PDFDocument(data: data))
        #expect(document.pageCount == 3)
    }

    @Test func deletingAPageRemovesOnlyThatPage() throws {
        let container = TestModelContainer.make()
        let context = container.mainContext
        let meeting = Meeting(title: "Two pages")
        context.insert(meeting)
        let keep = PaperNote(meeting: meeting, strokeCount: 1)
        let drop = PaperNote(meeting: meeting, strokeCount: 1)
        context.insert(keep)
        context.insert(drop)
        try context.save()

        try MeetingLibrary(context: context).deletePaperNote(drop, in: meeting)

        let remaining = try context.fetch(FetchDescriptor<PaperNote>())
        #expect(remaining.map(\.id) == [keep.id])
    }
}
