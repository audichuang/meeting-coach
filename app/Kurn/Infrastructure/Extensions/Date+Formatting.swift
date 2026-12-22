//
//  Date+Formatting.swift
//  Kurn
//

import Foundation

extension Date {
    // `DateFormatter` is expensive to create, so cache one per format. They are
    // configured once and never mutated afterwards, which makes reads thread-safe.
    private static let meetingFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        return formatter
    }()

    private static let isoDayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    // POSIX locale keeps the shape stable ("GMT-3", 24-hour clock) in every UI language.
    private static let titleStampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm O"
        return formatter
    }()

    private static let fileTimestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter
    }()

    private static let compactFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("Md jm")
        return formatter
    }()

    private static let shortTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter
    }()

    /// Short date + time for tight rows, localized. e.g. "11/30 21:54" (zh, en-GB) or "11/30, 9:54 PM" (en-US).
    var compactDisplay: String { Self.compactFormatter.string(from: self) }

    /// Medium date + short time, localized; recent days by name. e.g. "Today at 9:30 AM", "Jun 16, 2025 at 9:30 AM".
    var meetingDisplay: String { Self.meetingFormatter.string(from: self) }

    /// Time only, localized. e.g. "9:30 AM". Used where a full date is too
    /// long, e.g. a chip label distinguishing same-day summaries.
    var shortTime: String { Self.shortTimeFormatter.string(from: self) }

    /// Compact date used in default meeting titles. e.g. "2025-06-16".
    var isoDay: String { Self.isoDayFormatter.string(from: self) }

    /// Date, time and time zone used in default meeting titles.
    /// e.g. "2025-06-16 09:30 GMT-3".
    var titleStamp: String { Self.titleStampFormatter.string(from: self) }

    /// Timestamp suitable for unique file names. e.g. "20250616-093012".
    var fileTimestamp: String { Self.fileTimestampFormatter.string(from: self) }
}
