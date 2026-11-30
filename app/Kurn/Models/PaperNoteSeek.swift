//
//  PaperNoteSeek.swift
//  Kurn
//
//  Maps a tap on saved handwriting to the moment in the recording when that
//  ink was written. Uses each stroke's own creation date rather than its
//  index, because erasing, lasso moves and edits after the meeting all shift
//  stroke indices while the creation date travels with the stroke.
//

import CoreGraphics
import Foundation
import PencilKit

enum PaperNoteSeek {
    /// How far outside a stroke's bounds a tap still counts as on it, in page points.
    static let hitSlop: CGFloat = 12

    /// Recording offset to play from for a tap at `point` (page coordinates),
    /// or nil when no stroke is there or the stroke was not written during the
    /// recording.
    static func recordingOffset(
        at point: CGPoint,
        in drawing: PKDrawing,
        anchors: [PaperStrokeAnchor]
    ) -> TimeInterval? {
        guard let written = creationDate(ofStrokeAt: point, in: drawing) else { return nil }
        return recordingOffset(forStrokeWrittenAt: written, anchors: anchors)
    }

    /// Creation date of the tightest stroke whose bounds (plus `hitSlop`) hold `point`.
    static func creationDate(ofStrokeAt point: CGPoint, in drawing: PKDrawing) -> Date? {
        drawing.strokes
            .filter { $0.renderBounds.insetBy(dx: -hitSlop, dy: -hitSlop).contains(point) }
            .min { area($0.renderBounds) < area($1.renderBounds) }?
            .path.creationDate
    }

    /// Each anchor is saved a few seconds after the batch of strokes it covers
    /// began (`recordingOffset` is that start), so the first anchor saved at or
    /// after the stroke was written is the batch it belongs to. Playing from
    /// the batch start lands a moment before the stroke, which is where the
    /// words that prompted it were said. A stroke newer than every anchor was
    /// written after the recording and has no offset.
    static func recordingOffset(forStrokeWrittenAt written: Date, anchors: [PaperStrokeAnchor]) -> TimeInterval? {
        anchors
            .filter { $0.recordedAt >= written }
            .min { $0.recordedAt < $1.recordedAt }?
            .recordingOffset
    }

    private static func area(_ rect: CGRect) -> CGFloat { rect.width * rect.height }
}
