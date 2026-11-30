//
//  PaperRecordingLayoutUITests.swift
//  KurnUITests
//
//  Verifies the iPad mini "paper" recording screen in both portrait and
//  landscape:
//  - The paper canvas fills most of the screen in both orientations.
//  - In portrait, the coach is a bar below the paper (never over it) whose
//    chevron pulls up the live transcript.
//  - In landscape, the coach is a rail beside the paper; its lightbulb opens
//    the card, and dragging the grip expands the column and moves it across.
//  - Drawing strokes with the simulator pointer enables undo, survives
//    rotation, and renders read-only in meeting detail after stopping.
//
//  Uses the DEBUG-only local coach preview (`KURN_DEBUG_COACH_PREVIEW=1`) and
//  optional `MC_CAPTURE_FILE` / `MC_SHOT_DIR` test runner env vars; never
//  makes network or paid API calls.
//

import XCTest

@MainActor
final class PaperRecordingLayoutUITests: XCTestCase {

    override func tearDownWithError() throws {
        XCUIDevice.shared.orientation = .portrait
        try super.tearDownWithError()
    }

    func testPaperDominatesScreenInPortraitAndLandscapeOnIPadMini() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else {
            throw XCTSkip("Paper iPad layout test runs on iPad simulators")
        }

        let env = ProcessInfo.processInfo.environment
        let shotDir = env["MC_SHOT_DIR"]

        let app = XCUIApplication()
        app.launchArguments += [
            "UI-Testing-Screenshots",
            "UI-Testing-DisableAnimations",
            "-AppleLanguages", "(zh-Hant)",
            "-AppleLocale", "zh_TW"
        ]
        app.launchEnvironment["KURN_DEBUG_COACH_PREVIEW"] = "1"
        if let captureFile = env["MC_CAPTURE_FILE"], !captureFile.isEmpty {
            app.launchEnvironment["KURN_DEBUG_CAPTURE_FILE"] = captureFile
        }

        XCUIDevice.shared.orientation = .portrait
        // Skip the first-launch Sign in with Apple screen.
        app.launchArguments += ["-settings.coachSignInPromptShown", "YES"]
        // Start every run from a fresh install's layout (rail on the right) without the one-time hint.
        app.launchEnvironment["KURN_DEBUG_RESET_COACH_LAYOUT"] = "1"
        app.launchArguments += ["-coach.gripHintShown", "YES"]
        app.launch()

        // Open the recording screen from the primary Record button.
        let recordButton = app.buttons["meetings.record"].firstMatch
        XCTAssertTrue(recordButton.waitForExistence(timeout: 15), "Record button should be reachable")
        recordButton.tap()

        // Wait for the paper canvas (PKCanvasView is a UIScrollView) and the collapsed portrait coach bar.
        let canvas = app.scrollViews["paper.canvas"].firstMatch
        XCTAssertTrue(canvas.waitForExistence(timeout: 15), "Paper canvas should appear")

        let collapsedBar = app.descendants(matching: .any)["coach.portrait.bar"].firstMatch
        XCTAssertTrue(collapsedBar.waitForExistence(timeout: 15), "Portrait coach should be a bar below the paper")

        // The local preview's suggestion card shows in the bar, above its buttons.
        let cardText = app.staticTexts["coach.card.text"].firstMatch
        let cardPredicate = NSPredicate(format: "label CONTAINS %@", "下週交付範圍")
        XCTAssertTrue(cardText.waitForExistence(timeout: 15), "Preview suggestion card should appear in the portrait bar")
        let cardExpectation = XCTNSPredicateExpectation(predicate: cardPredicate, object: cardText)
        XCTAssertEqual(XCTWaiter.wait(for: [cardExpectation], timeout: 15), .completed, "Card text should be the preview suggestion")

        // Portrait layout assertions: paper dominates and the bar sits below it, not over the ink.
        let windowFrame = app.windows.firstMatch.frame
        let portraitCanvasFrame = canvas.frame
        let portraitAreaRatio = (portraitCanvasFrame.width * portraitCanvasFrame.height)
            / max(1, windowFrame.width * windowFrame.height)
        XCTAssertGreaterThan(portraitAreaRatio, 0.7, "Paper should occupy >70% of screen area in portrait (got \(portraitAreaRatio))")
        XCTAssertLessThanOrEqual(portraitCanvasFrame.maxY, collapsedBar.frame.minY + 1, "The coach bar must sit below the paper, not over it")
        XCTAssertLessThan(collapsedBar.frame.height / max(1, windowFrame.height), 0.2, "Collapsed bar must take <20% of height")

        // Draw a few strokes on the paper canvas using simulator pointer drags.
        drawStroke(on: canvas, from: CGVector(dx: 0.16, dy: 0.28), to: CGVector(dx: 0.72, dy: 0.30))
        drawStroke(on: canvas, from: CGVector(dx: 0.18, dy: 0.35), to: CGVector(dx: 0.60, dy: 0.37))

        // Switch to blue ink and draw a third stroke.
        let blueInk = app.buttons["paper.color.blue"].firstMatch
        if blueInk.exists { blueInk.tap() }
        drawStroke(on: canvas, from: CGVector(dx: 0.20, dy: 0.43), to: CGVector(dx: 0.76, dy: 0.45))

        // Switch to highlighter and mark an accent stroke.
        let highlighter = app.buttons["paper.tool.highlighter"].firstMatch
        if highlighter.exists { highlighter.tap() }
        drawStroke(on: canvas, from: CGVector(dx: 0.16, dy: 0.51), to: CGVector(dx: 0.56, dy: 0.51))

        // Return to pen.
        let pen = app.buttons["paper.tool.pen"].firstMatch
        if pen.exists { pen.tap() }

        let undoButton = app.buttons["paper.tool.undo"].firstMatch
        XCTAssertTrue(undoButton.exists && undoButton.isEnabled, "Undo should be enabled after drawing strokes")

        // Give debounced save a moment, then capture portrait screenshot (collapsed).
        Thread.sleep(forTimeInterval: 1.0)
        try saveScreenshot(named: "portrait-paper-collapsed", to: shotDir)

        // Pull up the live transcript below the paper, capture, then put it away.
        app.buttons["coach.portrait.expand"].firstMatch.tap()
        let drawer = app.descendants(matching: .any)["coach.portrait.drawer"].firstMatch
        XCTAssertTrue(drawer.waitForExistence(timeout: 5), "The chevron should pull up the live transcript")
        XCTAssertLessThanOrEqual(canvas.frame.maxY, drawer.frame.minY + 1, "The transcript must shrink the paper, not cover it")
        try saveScreenshot(named: "portrait-paper-expanded", to: shotDir)
        let collapseButton = app.buttons["coach.portrait.collapse"].firstMatch
        XCTAssertTrue(collapseButton.waitForExistence(timeout: 5))
        collapseButton.tap()
        XCTAssertTrue(app.buttons["coach.portrait.expand"].firstMatch.waitForExistence(timeout: 5), "The transcript should fold away again")

        // 收尾 opens one wrap-up sheet from the bar (the preview answers it locally).
        app.buttons["coach.wrapup"].firstMatch.tap()
        let wrapUpBar = app.navigationBars["收尾"]
        XCTAssertTrue(wrapUpBar.waitForExistence(timeout: 10), "收尾 should open the wrap-up sheet")
        XCTAssertEqual(app.navigationBars.matching(identifier: "收尾").count, 1, "Exactly one wrap-up sheet")
        wrapUpBar.buttons.firstMatch.tap()
        XCTAssertTrue(wrapUpBar.waitForNonExistence(timeout: 5), "Done should close the wrap-up sheet")

        // Rotate to landscape: the coach is a rail beside the paper.
        XCUIDevice.shared.orientation = .landscapeLeft
        Thread.sleep(forTimeInterval: 1.0)

        let landscapeWindow = app.windows.firstMatch.frame
        let coachColumn = app.descendants(matching: .any)["coach.landscape.column"].firstMatch
        XCTAssertTrue(coachColumn.waitForExistence(timeout: 10), "Coach column should sit beside paper in landscape")
        let landscapeCanvasFrame = canvas.frame
        XCTAssertLessThan(coachColumn.frame.width, 140, "The coach should start as the narrow rail (width \(coachColumn.frame.width))")
        let landscapeAreaRatio = (landscapeCanvasFrame.width * landscapeCanvasFrame.height)
            / max(1, landscapeWindow.width * landscapeWindow.height)
        XCTAssertGreaterThan(landscapeAreaRatio, 0.7, "Paper should occupy >70% of screen area beside the rail (got \(landscapeAreaRatio))")
        XCTAssertLessThanOrEqual(landscapeCanvasFrame.maxX, coachColumn.frame.minX + 2, "The rail must sit beside the paper, not overlap it")

        // The card waits behind the lightbulb and opens on tap.
        let railAsk = app.buttons["coach.rail.ask"].firstMatch
        XCTAssertTrue(railAsk.waitForExistence(timeout: 5))
        railAsk.tap()
        XCTAssertTrue(cardText.waitForExistence(timeout: 5), "The lightbulb should open the suggestion card")
        try saveScreenshot(named: "landscape-rail-card", to: shotDir)
        // Tapping outside closes the popover; the tap does not reach the paper.
        canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5)).tap()
        XCTAssertTrue(cardText.waitForNonExistence(timeout: 5), "Tapping outside should close the card popover")

        // Drag the grip toward the paper: the column expands.
        let grip = app.buttons["coach.column.grip"].firstMatch
        XCTAssertTrue(grip.exists)
        drag(grip, byX: -200)
        let askButton = app.buttons["coach.ask"].firstMatch
        XCTAssertTrue(askButton.waitForExistence(timeout: 5), "Dragging the grip toward the paper should expand the column")
        XCTAssertGreaterThan(coachColumn.frame.width, 260, "Expanded column width \(coachColumn.frame.width)")
        XCTAssertLessThanOrEqual(canvas.frame.maxX, coachColumn.frame.minX + 2, "The expanded column must sit beside the paper")

        // Drag it past the middle of the screen: it moves to the left and stays expanded.
        drag(grip, byX: -(landscapeWindow.width * 0.6))
        let movedLeft = NSPredicate { _, _ in coachColumn.frame.maxX < landscapeWindow.midX }
        XCTAssertEqual(
            XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: movedLeft, object: nil)], timeout: 5),
            .completed,
            "Dragging past the midline should move the column to the left (frame \(coachColumn.frame))"
        )
        XCTAssertTrue(askButton.exists, "Moving sides keeps the column expanded")
        XCTAssertGreaterThanOrEqual(canvas.frame.minX, coachColumn.frame.maxX - 2, "Paper stays beside the moved column")
        XCTAssertTrue(cardText.waitForExistence(timeout: 5), "Suggestion card should show in the expanded column")

        // Draw one more stroke in landscape to verify rotated drawing works.
        drawStroke(on: canvas, from: CGVector(dx: 0.18, dy: 0.60), to: CGVector(dx: 0.72, dy: 0.63))
        Thread.sleep(forTimeInterval: 1.0)
        try saveScreenshot(named: "landscape-paper-coach", to: shotDir)

        // Stop recording (if capture file was running >0.5s, recording + notes persist).
        let stopButton = app.buttons["recorder.stop"].firstMatch
        if stopButton.exists && stopButton.isEnabled {
            stopButton.tap()
            Thread.sleep(forTimeInterval: 1.5)
        }

        // Verify the saved notes page appears read-only in meeting detail when a recording saved.
        XCUIDevice.shared.orientation = .portrait
        Thread.sleep(forTimeInterval: 0.8)
        let meetingPredicate = NSPredicate(format: "label CONTAINS '2026-' OR label CONTAINS '會議 –' OR label CONTAINS 'Meeting –'")
        let recordedMeetingRow = app.buttons.matching(meetingPredicate).firstMatch
        let meetingTarget = recordedMeetingRow.waitForExistence(timeout: 5)
            ? recordedMeetingRow
            : app.staticTexts.matching(meetingPredicate).firstMatch
        XCTAssertTrue(meetingTarget.waitForExistence(timeout: 5), "Recorded meeting should appear in the meetings list")
        meetingTarget.tap()
        // Post-meeting auto-transcription surfaces an expected "missing API key" dialog when running offline.
        let okButton = app.buttons.matching(NSPredicate(format: "label == '好' OR label == 'OK'")).firstMatch
        if okButton.waitForExistence(timeout: 3) {
            okButton.tap()
        }
        let savedNote = app.buttons["detail.paper.note"].firstMatch
        XCTAssertTrue(savedNote.waitForExistence(timeout: 8), "Saved handwritten notes should appear read-only in meeting detail")
        try saveScreenshot(named: "detail-paper-notes", to: shotDir)
        savedNote.tap()
        let readonlyCanvas = app.scrollViews["paper.canvas.readonly"].firstMatch
        XCTAssertTrue(readonlyCanvas.waitForExistence(timeout: 5), "Read-only full-page note viewer should open")
        try saveScreenshot(named: "detail-paper-viewer", to: shotDir)
    }

    func testPortraitCollapsedBarShowsStoppedCoachStatusOverLastCard() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else {
            throw XCTSkip("Paper iPad layout test runs on iPad simulators")
        }

        let env = ProcessInfo.processInfo.environment
        let shotDir = env["MC_SHOT_DIR"]

        let app = XCUIApplication()
        app.launchArguments += [
            "UI-Testing-Screenshots",
            "UI-Testing-DisableAnimations",
            "-AppleLanguages", "(zh-Hant)",
            "-AppleLocale", "zh_TW"
        ]
        app.launchEnvironment["KURN_DEBUG_COACH_PREVIEW"] = "1"
        app.launchEnvironment["KURN_DEBUG_COACH_PREVIEW_STOP"] = "quota"
        if let captureFile = env["MC_CAPTURE_FILE"], !captureFile.isEmpty {
            app.launchEnvironment["KURN_DEBUG_CAPTURE_FILE"] = captureFile
        }

        XCUIDevice.shared.orientation = .portrait
        // Skip the first-launch Sign in with Apple screen.
        app.launchArguments += ["-settings.coachSignInPromptShown", "YES"]
        // Start every run from a fresh install's layout (rail on the right) without the one-time hint.
        app.launchEnvironment["KURN_DEBUG_RESET_COACH_LAYOUT"] = "1"
        app.launchArguments += ["-coach.gripHintShown", "YES"]
        app.launch()

        let recordButton = app.buttons["meetings.record"].firstMatch
        XCTAssertTrue(recordButton.waitForExistence(timeout: 15), "Record button should be reachable")
        recordButton.tap()

        let canvas = app.scrollViews["paper.canvas"].firstMatch
        XCTAssertTrue(canvas.waitForExistence(timeout: 15), "Paper canvas should appear")

        let collapsedBar = app.descendants(matching: .any)["coach.portrait.bar"].firstMatch
        XCTAssertTrue(collapsedBar.waitForExistence(timeout: 15), "Portrait coach bar should appear")

        // The preview emits a card first and then triggers HTTP 402 stop;
        // the bar must say the AI stopped and drop the stale card.
        let status = app.staticTexts["coach.status.text"].firstMatch
        let stoppedPredicate = NSPredicate(format: "label CONTAINS %@", "本月額度已用完")
        let stoppedExpectation = XCTNSPredicateExpectation(predicate: stoppedPredicate, object: status)
        XCTAssertEqual(
            XCTWaiter.wait(for: [stoppedExpectation], timeout: 15),
            .completed,
            "Portrait bar should show the stopped status in words (label: \(status.label))"
        )
        XCTAssertFalse(
            app.staticTexts["coach.card.text"].exists,
            "Portrait bar must not keep showing the stale suggestion card once stopped"
        )

        drawStroke(on: canvas, from: CGVector(dx: 0.16, dy: 0.30), to: CGVector(dx: 0.70, dy: 0.32))
        Thread.sleep(forTimeInterval: 0.8)
        try saveScreenshot(named: "portrait-paper-collapsed-stopped", to: shotDir)
    }

    /// iPhone gets the same paper screen: paper fills portrait with the coach bar
    /// below it, a stroke enables undo, and landscape keeps the bar (too narrow
    /// for a column beside usable paper).
    func testPaperShowsOnIPhoneWithCollapsedCoach() throws {
        guard UIDevice.current.userInterfaceIdiom == .phone else {
            throw XCTSkip("Paper iPhone layout test runs on iPhone simulators")
        }
        let env = ProcessInfo.processInfo.environment
        let shotDir = env["MC_SHOT_DIR"]

        let app = XCUIApplication()
        app.launchArguments += [
            "UI-Testing-Screenshots",
            "UI-Testing-DisableAnimations",
            "-AppleLanguages", "(zh-Hant)",
            "-AppleLocale", "zh_TW"
        ]
        app.launchEnvironment["KURN_DEBUG_COACH_PREVIEW"] = "1"
        if let captureFile = env["MC_CAPTURE_FILE"], !captureFile.isEmpty {
            app.launchEnvironment["KURN_DEBUG_CAPTURE_FILE"] = captureFile
        }
        XCUIDevice.shared.orientation = .portrait
        // Skip the first-launch Sign in with Apple screen.
        app.launchArguments += ["-settings.coachSignInPromptShown", "YES"]
        // Start every run from a fresh install's layout (rail on the right) without the one-time hint.
        app.launchEnvironment["KURN_DEBUG_RESET_COACH_LAYOUT"] = "1"
        app.launchArguments += ["-coach.gripHintShown", "YES"]
        app.launch()

        let recordButton = app.buttons["meetings.record"].firstMatch
        XCTAssertTrue(recordButton.waitForExistence(timeout: 15), "Record button should be reachable")
        recordButton.tap()

        let canvas = app.scrollViews["paper.canvas"].firstMatch
        XCTAssertTrue(canvas.waitForExistence(timeout: 15), "iPhone should show the paper canvas")
        let collapsedBar = app.descendants(matching: .any)["coach.portrait.bar"].firstMatch
        XCTAssertTrue(collapsedBar.waitForExistence(timeout: 15), "Portrait coach should be a bar below the paper")
        // Without MC_CAPTURE_FILE the simulator has no microphone and the recorder reports it.
        let okButton = app.buttons.matching(NSPredicate(format: "label == '好' OR label == 'OK'")).firstMatch
        if okButton.waitForExistence(timeout: 2) { okButton.tap() }

        let windowFrame = app.windows.firstMatch.frame
        let areaRatio = (canvas.frame.width * canvas.frame.height) / max(1, windowFrame.width * windowFrame.height)
        XCTAssertGreaterThan(areaRatio, 0.6, "Paper should dominate the iPhone portrait screen (got \(areaRatio))")
        XCTAssertLessThan(collapsedBar.frame.height / max(1, windowFrame.height), 0.25, "Collapsed bar must stay small")
        XCTAssertLessThanOrEqual(canvas.frame.maxY, collapsedBar.frame.minY + 1, "The coach bar must sit below the paper")
        let moreTools = app.buttons["paper.tool.more"].firstMatch
        XCTAssertTrue(moreTools.exists && moreTools.isHittable, "The compact palette keeps redo reachable behind ⋯")

        drawStroke(on: canvas, from: CGVector(dx: 0.16, dy: 0.30), to: CGVector(dx: 0.72, dy: 0.32))
        drawStroke(on: canvas, from: CGVector(dx: 0.18, dy: 0.38), to: CGVector(dx: 0.60, dy: 0.40))
        let undoButton = app.buttons["paper.tool.undo"].firstMatch
        XCTAssertTrue(undoButton.exists && undoButton.isEnabled, "Undo should be enabled after drawing on iPhone")
        Thread.sleep(forTimeInterval: 1.0)
        try saveScreenshot(named: "iphone-portrait-paper-collapsed", to: shotDir)

        XCUIDevice.shared.orientation = .landscapeLeft
        Thread.sleep(forTimeInterval: 1.0)
        XCTAssertFalse(app.descendants(matching: .any)["coach.landscape.column"].exists, "iPhone landscape has no room for a column")
        XCTAssertTrue(collapsedBar.waitForExistence(timeout: 10), "iPhone landscape keeps the coach bar")
        XCTAssertLessThanOrEqual(canvas.frame.maxY, collapsedBar.frame.minY + 1, "The coach bar must sit below the paper")
        try saveScreenshot(named: "iphone-landscape-paper-coach", to: shotDir)
    }

    private func drag(_ element: XCUIElement, byX distance: CGFloat) {
        let start = element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: distance, dy: 0)))
    }

    private func drawStroke(on element: XCUIElement, from start: CGVector, to end: CGVector) {
        let startCoord = element.coordinate(withNormalizedOffset: start)
        let endCoord = element.coordinate(withNormalizedOffset: end)
        startCoord.press(forDuration: 0.05, thenDragTo: endCoord)
    }

    private func saveScreenshot(named name: String, to directory: String?) throws {
        guard let directory, !directory.isEmpty else { return }
        let dirURL = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        let image = XCUIScreen.main.screenshot().image
        // Normalize orientation so landscape screenshots render upright in viewers.
        let rendererFormat = UIGraphicsImageRendererFormat()
        rendererFormat.scale = image.scale
        let normalized = UIGraphicsImageRenderer(size: image.size, format: rendererFormat).image { _ in
            image.draw(in: CGRect(origin: .zero, size: image.size))
        }
        guard let data = normalized.pngData() else { return }
        try data.write(to: dirURL.appendingPathComponent("\(name).png"))
    }
}
