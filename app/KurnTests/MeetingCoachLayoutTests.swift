//
//  MeetingCoachLayoutTests.swift
//  KurnTests
//
//  The pure rules behind the recording screen's coach layout: side column or
//  bottom bar by size, where a grip drag lands, migrating the old
//  hide-transcript preference, and keeping the paper's zoom when its width changes.
//

import CoreGraphics
import Foundation
import Testing
@testable import Kurn

struct MeetingCoachLayoutTests {

    @Test func sideColumnOnlyWhenThePaperKeepsRoomNextToTheExpandedColumn() {
        let iPadLandscape = CGSize(width: 1_133, height: 724)
        #expect(MeetingCoachLayout.mode(containerSize: iPadLandscape, prefersRail: true) == .rail)
        #expect(MeetingCoachLayout.mode(containerSize: iPadLandscape, prefersRail: false) == .expanded)
        // Portrait iPad, iPhone portrait and landscape, and a half-screen split view get the bar.
        for size in [CGSize(width: 744, height: 1_113), CGSize(width: 402, height: 790),
                     CGSize(width: 750, height: 381), CGSize(width: 566, height: 724)] {
            #expect(MeetingCoachLayout.mode(containerSize: size, prefersRail: true) == .bottomBar)
            #expect(MeetingCoachLayout.mode(containerSize: size, prefersRail: false) == .bottomBar)
        }
    }

    @Test func gripDropPastTheMidlineMovesTheColumnAndKeepsItsWidth() {
        let width: CGFloat = 1_133
        let movedLeft = MeetingCoachLayout.resolveGripDrop(
            isRail: true, onLeading: false, locationX: 400, translationX: -600, containerWidth: width
        )
        #expect(movedLeft == (true, true))
        let movedRight = MeetingCoachLayout.resolveGripDrop(
            isRail: false, onLeading: true, locationX: 700, translationX: 400, containerWidth: width
        )
        #expect(movedRight == (false, false))
    }

    @Test func gripDropTowardThePaperExpandsAndTowardTheEdgeCollapses() {
        let width: CGFloat = 1_133
        // Trailing column: the paper is to the left.
        #expect(MeetingCoachLayout.resolveGripDrop(
            isRail: true, onLeading: false, locationX: 900, translationX: -120, containerWidth: width
        ) == (false, false))
        #expect(MeetingCoachLayout.resolveGripDrop(
            isRail: false, onLeading: false, locationX: 900, translationX: 80, containerWidth: width
        ) == (true, false))
        // Leading column: the paper is to the right.
        #expect(MeetingCoachLayout.resolveGripDrop(
            isRail: true, onLeading: true, locationX: 200, translationX: 120, containerWidth: width
        ) == (false, true))
        // A small wobble changes nothing.
        #expect(MeetingCoachLayout.resolveGripDrop(
            isRail: true, onLeading: false, locationX: 1_000, translationX: -10, containerWidth: width
        ) == (true, false))
    }

    @Test func migrationCarriesTheOldTranscriptChoiceAndDefaultsFreshInstallsToTheRail() throws {
        func defaults(_ setUp: (UserDefaults) -> Void) throws -> UserDefaults {
            let name = "MeetingCoachLayoutTests.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: name))
            defaults.removePersistentDomain(forName: name)
            setUp(defaults)
            MeetingCoachDisplay.migrate(defaults)
            return defaults
        }
        let fresh = try defaults { _ in }
        #expect(fresh.object(forKey: MeetingCoachDisplay.columnRailKey) as? Bool == true)

        let hidden = try defaults { $0.set(true, forKey: MeetingCoachDisplay.transcriptHiddenKey) }
        #expect(hidden.object(forKey: MeetingCoachDisplay.columnRailKey) as? Bool == true)
        #expect(hidden.object(forKey: MeetingCoachDisplay.transcriptHiddenKey) == nil)

        let shown = try defaults { $0.set(false, forKey: MeetingCoachDisplay.transcriptHiddenKey) }
        #expect(shown.object(forKey: MeetingCoachDisplay.columnRailKey) as? Bool == false)

        // An existing column choice wins over a leftover old key.
        let chosen = try defaults {
            $0.set(false, forKey: MeetingCoachDisplay.columnRailKey)
            $0.set(true, forKey: MeetingCoachDisplay.transcriptHiddenKey)
        }
        #expect(chosen.object(forKey: MeetingCoachDisplay.columnRailKey) as? Bool == false)
    }

    @Test func widthChangeKeepsTheUsersRelativeZoomAndPagePosition() {
        // Zoomed to 2× of fit and scrolled; the column expands and the paper narrows.
        let oldFit: CGFloat = 1.0
        let newFit: CGFloat = 0.8
        let result = PaperCanvasMetrics.preservedViewport(
            oldZoom: 2.0, oldFit: oldFit, newFit: newFit,
            oldOffset: CGPoint(x: 300, y: 1_000),
            newContentSize: CGSize(width: 744 * 1.6, height: 3_000),
            newViewportSize: CGSize(width: 595, height: 700)
        )
        #expect(abs(result.zoom - 1.6) < 0.0001)
        // The same page point stays at the top-left: offset scales with the zoom.
        #expect(abs(result.offset.x - 240) < 0.0001)
        #expect(abs(result.offset.y - 800) < 0.0001)
    }

    @MainActor
    @Test func paperOpensAtTheTopAndKeepsTheUsersZoomWhenItsWidthChanges() {
        let container = PaperCanvasContainerView(pageWidth: 744)
        container.frame = CGRect(x: 0, y: 0, width: 1_050, height: 700)
        container.layoutIfNeeded()
        let canvas = container.canvasView
        let fit = PaperCanvasMetrics.displayScale(forViewportWidth: 1_050, pageWidth: 744)
        #expect(abs(canvas.zoomScale - fit) < 0.001)
        #expect(canvas.contentOffset == .zero)

        canvas.setZoomScale(fit * 2, animated: false)
        canvas.contentOffset = CGPoint(x: 120, y: 300)
        container.frame.size.width = 700   // the coach column expands
        container.layoutIfNeeded()
        let newFit = PaperCanvasMetrics.displayScale(forViewportWidth: 700, pageWidth: 744)
        #expect(abs(canvas.zoomScale - newFit * 2) < 0.001)
        #expect(abs(canvas.contentOffset.y - 300 * newFit / fit) < 1)
    }

    @Test func widthChangeAtFitStaysAtFitAndClampsTheOffset() {
        let result = PaperCanvasMetrics.preservedViewport(
            oldZoom: 0.8, oldFit: 0.8, newFit: 1.0,
            oldOffset: CGPoint(x: 0, y: 2_000),
            newContentSize: CGSize(width: 744, height: 2_200),
            newViewportSize: CGSize(width: 744, height: 700)
        )
        #expect(abs(result.zoom - 1.0) < 0.0001)
        #expect(result.offset.x == 0)
        #expect(result.offset.y == 1_500)   // clamped to contentHeight - viewportHeight
    }
}
