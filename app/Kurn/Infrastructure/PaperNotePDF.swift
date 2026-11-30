//
//  PaperNotePDF.swift
//  Kurn
//
//  Renders handwritten notes into a PDF: each page is one paper-proportioned
//  slice of the endless note, ink drawn under the light appearance (as the
//  canvas shows it) on the warm paper colour.
//

import PencilKit
import UIKit

enum PaperNotePDF {
    /// Page height as a multiple of the note's page width (A4 proportion).
    static let pageAspect: CGFloat = 1.414
    /// Pixel density the ink is rasterized at inside each PDF page.
    static let inkScale: CGFloat = 2

    /// Page rects (in note coordinates) covering every stroke, top to bottom.
    /// An empty drawing still yields one blank page.
    static func pageRects(drawingBounds: CGRect, pageWidth: CGFloat) -> [CGRect] {
        let width = max(200, pageWidth)
        let height = (width * pageAspect).rounded()
        let maxY = drawingBounds.isNull ? 0 : drawingBounds.maxY
        let count = max(1, Int((maxY / height).rounded(.up)))
        return (0..<count).map { CGRect(x: 0, y: CGFloat($0) * height, width: width, height: height) }
    }

    /// One document holding every note in order, each starting on a new page.
    @MainActor
    static func render(_ notes: [(drawing: PKDrawing, pageWidth: CGFloat)]) -> Data {
        let pages = notes.flatMap { note in
            pageRects(drawingBounds: note.drawing.bounds, pageWidth: note.pageWidth).map { (note.drawing, $0) }
        }
        let firstPage = pages.first?.1 ?? CGRect(x: 0, y: 0, width: 744, height: 744 * pageAspect)
        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(origin: .zero, size: firstPage.size))
        return renderer.pdfData { context in
            for (drawing, rect) in pages {
                let pageBounds = CGRect(origin: .zero, size: rect.size)
                context.beginPage(withBounds: pageBounds, pageInfo: [:])
                PaperCanvasMetrics.paperBackgroundColor.setFill()
                context.fill(pageBounds)
                var ink = UIImage()
                UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
                    ink = drawing.image(from: rect, scale: inkScale)
                }
                ink.draw(in: pageBounds)
            }
        }
    }

    /// Writes `render(notes)` to a protected temporary file for the share sheet.
    @MainActor
    static func temporaryFile(_ notes: [(drawing: PKDrawing, pageWidth: CGFloat)], suggestedName: String) throws -> URL {
        try MeetingExport.temporaryFile(data: render(notes), suggestedName: suggestedName, fileExtension: "pdf")
    }
}
