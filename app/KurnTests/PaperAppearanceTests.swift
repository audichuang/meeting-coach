//
//  PaperAppearanceTests.swift
//  KurnTests
//
//  Dark handwriting paper: the appearance decision, colour mapping, thumbnail
//  cache key, and the Pencil squeeze policy.
//

import PencilKit
import SwiftUI
import Testing
import UIKit
@testable import Kurn

@MainActor
struct PaperAppearanceTests {
    @Test func darkOnlyWhenFollowingAndSystemDark() {
        #expect(PaperAppearance.resolve(followsSystemDarkMode: true, systemIsDark: true) == .dark)
        #expect(PaperAppearance.resolve(followsSystemDarkMode: true, systemIsDark: false) == .light)
        #expect(PaperAppearance.resolve(followsSystemDarkMode: false, systemIsDark: true) == .light)
        #expect(PaperAppearance.resolve(followsSystemDarkMode: false, systemIsDark: false) == .light)
    }

    @Test func chromeSchemeFollowsPaper() {
        #expect(PaperCanvasMetrics.paperColorScheme(.light) == .light)
        #expect(PaperCanvasMetrics.paperColorScheme(.dark) == .dark)
    }

    @Test func paperColoursDifferAndLightKeepsWarmWhite() {
        #expect(PaperAppearance.light.backgroundColor == PaperCanvasMetrics.paperBackgroundColor)
        #expect(PaperAppearance.dark.backgroundColor != PaperAppearance.light.backgroundColor)
        #expect(PaperAppearance.dark.ruledLineColor != PaperAppearance.light.ruledLineColor)
    }

    private func luminance(_ color: UIColor) -> CGFloat {
        var white: CGFloat = 0
        color.getWhite(&white, alpha: nil)
        return white
    }

    @Test func darkPaperShowsDarkInkLighterAndLeavesLightAlone() throws {
        let charcoal = try #require(PaperInkColor.palette.first { $0.id == "charcoal" }).penColor
        #expect(PaperAppearance.light.displayInk(charcoal) == charcoal)
        #expect(luminance(PaperAppearance.dark.displayInk(charcoal)) > luminance(charcoal) + 0.4)
    }

    @Test func swatchShowsInkAsItAppears() throws {
        let blue = try #require(PaperInkColor.palette.first { $0.id == "blue" })
        #expect(blue.displayColor(for: .pen) == Color(uiColor: blue.penColor))
        #expect(blue.displayColor(for: .pen, appearance: .dark) == Color(uiColor: PaperAppearance.dark.displayInk(blue.penColor)))
        #expect(blue.displayColor(for: .pen, appearance: .dark) != blue.displayColor(for: .pen))
    }

    @Test func thumbnailRendersAgainWhenAppearanceChanges() {
        let note = PaperNote(
            recordingID: UUID(),
            drawingData: Data([1]),
            pageWidth: PaperNote.defaultPageWidth
        )
        var decodes = 0
        let cache = PaperNoteThumbnailCache()
        for appearance in [PaperAppearance.light, .light, .dark, .dark, .light] {
            _ = cache.image(
                for: note,
                displayScale: 2,
                appearance: appearance,
                decode: { _ in decodes += 1; return PKDrawing() }
            )
        }
        // light, then dark, then light again: three changes, so three decodes.
        #expect(decodes == 3)
    }

    // MARK: - Squeeze

    private let now = Date(timeIntervalSince1970: 1_760_000_000)

    private func ask(
        ended: Bool = true, enabled: Bool = true, ignore: Bool = false, last: Date? = nil, at: Date? = nil
    ) -> Bool {
        PaperSqueezePolicy.shouldAsk(
            isEnded: ended, settingEnabled: enabled, systemIgnoresSqueeze: ignore,
            lastAskAt: last, now: at ?? now
        )
    }

    @Test func squeezeAsksOnlyOnEndedWhenEnabled() {
        #expect(ask())
        #expect(!ask(ended: false))
        #expect(!ask(enabled: false))
        #expect(!ask(ignore: true))
    }

    @Test func squeezeIsDebouncedForTenSeconds() {
        #expect(!ask(last: now.addingTimeInterval(-9.9)))
        #expect(ask(last: now.addingTimeInterval(-10)))
        #expect(ask(last: now.addingTimeInterval(-60)))
    }

    // MARK: - Double tap

    @Test func doubleTapTogglesEraserAndReturnsToTheToolInUse() {
        var tools = PaperToolState()
        tools.kind = .highlighter
        tools.applyPencilDoubleTap(.switchEraser)
        #expect(tools.kind == .eraser)
        tools.applyPencilDoubleTap(.switchEraser)
        #expect(tools.kind == .highlighter)
    }

    @Test func doubleTapFollowsTheSystemPreference() {
        var tools = PaperToolState()
        tools.applyPencilDoubleTap(.ignore)
        #expect(tools.kind == .pen)
        tools.kind = .lasso
        tools.applyPencilDoubleTap(.switchPrevious)
        #expect(tools.kind == .pen)
        tools.applyPencilDoubleTap(.switchPrevious)
        #expect(tools.kind == .lasso)
        tools.applyPencilDoubleTap(.showColorPalette)
        #expect(tools.kind == .eraser)
    }

    @Test func settingsDefaultOn() throws {
        let suite = "paper-appearance-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        #expect(settings.paperFollowsDarkMode)
        #expect(settings.pencilSqueezeAsksCoach)
    }
}
