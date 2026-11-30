//
//  PaperAppearance.swift
//  Kurn
//
//  Light or dark look of the handwriting paper. Dark paper only changes how stored
//  ink is rendered (PencilKit converts light-style ink colours for a dark
//  canvas); stored stroke colours are never rewritten. PDF export and sharing
//  stay on white paper with the original ink.
//

import PencilKit
import SwiftUI
import UIKit

enum PaperAppearance: String, Equatable {
    case light
    case dark

    /// Dark only when the user follows the system and the system is dark.
    static func resolve(followsSystemDarkMode: Bool, systemIsDark: Bool) -> PaperAppearance {
        followsSystemDarkMode && systemIsDark ? .dark : .light
    }

    var colorScheme: ColorScheme { self == .dark ? .dark : .light }
    var interfaceStyle: UIUserInterfaceStyle { self == .dark ? .dark : .light }

    var backgroundColor: UIColor {
        self == .dark
            ? UIColor(red: 0.122, green: 0.122, blue: 0.110, alpha: 1.0)
            : PaperCanvasMetrics.paperBackgroundColor
    }

    var ruledLineColor: UIColor {
        self == .dark
            ? UIColor(red: 0.80, green: 0.84, blue: 0.82, alpha: 0.14)
            : UIColor(red: 0.85, green: 0.88, blue: 0.86, alpha: 0.62)
    }

    /// How a stored (light-style) ink colour looks on this paper. iOS exposes
    /// PencilKit's own light/dark conversion as `convertColor`; the
    /// `invertColor` variant in the header is macOS and visionOS only.
    func displayInk(_ stored: UIColor) -> UIColor {
        guard self == .dark else { return stored }
        return PKInkingTool.convertColor(stored, from: .light, to: .dark)
    }
}

/// Decides whether a Pencil Pro squeeze on the recorder paper asks the coach 「我該說什麼」.
enum PaperSqueezePolicy {
    /// At most one ask per this many seconds, so a long or repeated squeeze costs one request.
    static let minimumInterval: TimeInterval = 10

    /// Only the ended phase counts. Our own setting is the opt-in: it overrides the
    /// system's squeeze action (switch tool, palette, shortcut) while on, because the
    /// paper has no PKToolPicker for those actions to act on. A system action of
    /// "ignore" is the user explicitly turning the squeeze off, so that is honoured.
    static func shouldAsk(
        isEnded: Bool,
        settingEnabled: Bool,
        systemIgnoresSqueeze: Bool,
        lastAskAt: Date?,
        now: Date
    ) -> Bool {
        guard isEnded, settingEnabled, !systemIgnoresSqueeze else { return false }
        guard let lastAskAt else { return true }
        return now.timeIntervalSince(lastAskAt) >= minimumInterval
    }
}
