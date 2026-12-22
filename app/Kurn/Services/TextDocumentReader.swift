//
//  TextDocumentReader.swift
//  Kurn
//
//  Reads a plain-text or Markdown document attached to a meeting, with the
//  same result and failures as `PDFTextExtractor` so both kinds go through
//  one import. Synchronous: callers run it off the main actor.
//

import Foundation
import UniformTypeIdentifiers

enum TextDocumentReader {
    /// Largest file read at all; far beyond any notes, small enough to hold in memory.
    static let maxFileBytes = 10 * 1_024 * 1_024

    /// What the Files picker offers besides PDF.
    static let contentTypes: [UTType] = [.plainText] + ["md", "markdown"].compactMap { UTType(filenameExtension: $0) }

    static func isText(_ url: URL) -> Bool {
        guard let type = UTType(filenameExtension: url.pathExtension.lowercased()) else { return false }
        return contentTypes.contains { type.conforms(to: $0) }
    }

    static func extract(
        from url: URL,
        maxCharacters: Int = PDFTextExtractor.maxCharacters,
        maxFileBytes: Int = Self.maxFileBytes
    ) throws(PDFTextExtractor.Failure) -> PDFTextExtraction {
        if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size > maxFileBytes {
            throw .tooLarge
        }
        guard let data = try? Data(contentsOf: url), let decoded = decode(data) else { throw .unreadable }
        let text = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
        return PDFTextExtraction(
            pageCount: 0,
            text: text.isEmpty ? nil : String(text.prefix(maxCharacters)),
            isTruncated: text.count > maxCharacters
        )
    }

    /// UTF-8, or whatever Foundation detects (Big5 and UTF-16 files are still common in Taiwan).
    private static func decode(_ data: Data) -> String? {
        if let text = String(data: data, encoding: .utf8) { return text }
        var converted: NSString?
        let encoding = NSString.stringEncoding(for: data, encodingOptions: nil, convertedString: &converted, usedLossyConversion: nil)
        return encoding == 0 ? nil : converted as String?
    }
}
