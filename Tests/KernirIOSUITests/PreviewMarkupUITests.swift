import XCTest

/// Markup in the preview of an archive that takes edits (#3 slice 6): Quick Look hands its edited copy
/// back (`.createCopy`) and it goes in as one Update step. Then the archive has changes (Save on the
/// bar) and one Undo takes the update back. iOS shows no undo action name outside a hardware keyboard's
/// menu: one Undo leaving nothing to save is the iOS form of "Undo Update “b.png”".
@MainActor
final class PreviewMarkupUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    /// b.png previewed, Markup on, a stroke, Markup off; the preview closed, the archive has a change to save,
    /// and one Undo takes all of it back.
    func testMarkupSavesBackAsOneUpdate() throws {
        let app = try openPreview(of: "b.png", prefix: "MarkupSave")
        try app.drawInMarkup(title: "b")
        app.screenClosePreview()

        app.assertSaveOnBar()
        app.undoFromBar()
        XCTAssertTrue(app.navigationBars.buttons["Save"].firstMatch.waitForNonExistence(timeout: 5),
                      "one Undo left a change to save: the Markup edit was more than one step\n\(app.debugDescription)")
        let undo = app.navigationBars.buttons["Undo"].firstMatch
        XCTAssertTrue(undo.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(undo.isEnabled, "Undo still enabled after taking the Markup edit back\n\(app.debugDescription)")
    }

    /// ws3's case for the refresh logic: Markup on b.png, a stroke, Markup off, then a swipe to c.jpg at once, while the
    /// edit goes in. The preview stays on c (no snap back to b once the save lands), and the update is
    /// still recorded.
    func testSwipeToNextImageRightAfterMarkupDoneStaysThere() throws {
        let app = try openPreview(of: "b.png", prefix: "MarkupSwipe")
        try app.drawInMarkup(title: "b")
        app.screenSwipeToNextPage()
        XCTAssertTrue(app.previewBar("c").waitForExistence(timeout: 8),
                      "the swipe after Markup did not show c\n\(app.debugDescription)")
        // The save lands within a second or two: c stays all that time, b never comes back.
        let titles = app.previewTitles(for: 4)
        app.attachScreenshot("after the swipe, the save landed")
        XCTAssertFalse(titles.isEmpty, "no preview bar title read while the save landed\n\(app.debugDescription)")
        XCTAssertFalse(titles.contains { $0 == "b" || $0.hasPrefix("b.") },
                       "the preview snapped back to b after the swipe: titles seen \(titles)\n\(app.debugDescription)")
        XCTAssertTrue(app.previewBar("c").waitForExistence(timeout: 5),
                      "the preview no longer shows c: titles seen \(titles)\n\(app.debugDescription)")
        app.screenClosePreview()

        app.assertSaveOnBar()
        app.undoFromBar()
        XCTAssertTrue(app.navigationBars.buttons["Save"].firstMatch.waitForNonExistence(timeout: 5),
                      "one Undo left a change to save\n\(app.debugDescription)")
    }

    /// The four images' archive opened from disk, `name` previewed with its bars shown.
    private func openPreview(of name: String, prefix: String) throws -> XCUIApplication {
        let zip = try SwipeArchive.write(SwipeArchive.images(), prefix: prefix)
        let app = XCUIApplication()
        app.launchOpening(fileAt: zip)
        let row = app.row(name)
        app.waitForArchive(row)
        row.tap()
        let title = (name as NSString).deletingPathExtension
        XCTAssertTrue(app.previewController.waitForExistence(timeout: 15), "the preview did not come up\n\(app.debugDescription)")
        // An image opens with its bars hidden on iPhone: a tap shows them.
        if !app.previewBar(title).waitForExistence(timeout: 3) {
            app.screenTap(at: CGPoint(x: app.previewController.frame.midX, y: app.previewController.frame.midY))
        }
        XCTAssertTrue(app.previewBar(title).waitForExistence(timeout: 10),
                      "the preview's bar for \(title) did not come up\n\(app.debugDescription)")
        return app
    }
}

/// Quick Look offers no Markup on the preview: the test stops there (a failure, not a skip).
struct MarkupUnavailable: Error, CustomStringConvertible {
    let description: String
}

extension XCUIApplication {
    /// Quick Look's Markup toggle: a Switch, the bar's pen (bottom left on iPhone, which moves to the top
    /// bar while Markup is on; on the top bar on iPad), value 1 while Markup is on; toggled off, it ends
    /// Markup (iOS 27 has no Markup Done button).
    var previewMarkupButton: XCUIElement {
        previewController.descendants(matching: .any)["QLOverlayMarkupButtonAccessibilityIdentifier"]
    }

    /// Markup's own Undo while Markup is on: on the preview's bar on iPhone; on iPad (regular width) the
    /// bar has none and PencilKit's tool palette at the bottom carries it ("Undo-Button").
    var previewMarkupUndo: XCUIElement {
        Self.markupUndoInPalette ? previewController.buttons[Self.paletteUndoIdentifier].firstMatch
            : previewController.navigationBars.buttons["Undo"]
    }

    /// iPad: Markup's Undo is in PencilKit's palette, not on the preview's bar (`previewMarkupUndo`).
    static var markupUndoInPalette: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    /// PencilKit's palette Undo, by its identifier.
    static let paletteUndoIdentifier = "Undo-Button"

    /// A tap on the screen at `point` (points, top left), through SpringBoard. The preview's Markup page
    /// at times never reports its animations done: an element's tap then waits 60 s for the app to idle
    /// before and again after the event, a SpringBoard tap only before it: the waits after a tap here
    /// start once the stall is over.
    func screenTap(at point: CGPoint) {
        screenPoint(point).tap()
    }

    func screenTap(_ element: XCUIElement) {
        screenTap(at: CGPoint(x: element.frame.midX, y: element.frame.midY))
    }

    func screenPoint(_ point: CGPoint) -> XCUICoordinate {
        XCUIApplication(bundleIdentifier: "com.apple.springboard")
            .coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: point.x, dy: point.y))
    }

    /// The point at `dx`, `dy` of the preview's frame.
    func previewPoint(_ dx: CGFloat, _ dy: CGFloat) -> CGPoint {
        let bounds = previewController.frame
        return CGPoint(x: bounds.minX + bounds.width * dx, y: bounds.minY + bounds.height * dy)
    }

    /// The preview shows `title`'s image with its bars: Markup on, a stroke across the image, Markup
    /// off. Throws when Quick Look offers no Markup (the archive takes edits: `editingModeFor` must allow
    /// them); fails when Markup or the stroke can't be driven.
    func drawInMarkup(title: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let markup = previewMarkupButton
        guard markup.waitForExistence(timeout: 5) else {
            attachScreenshot("no Markup button")
            throw MarkupUnavailable(description: "Quick Look's bars show no Markup toggle "
                + "(QLOverlayMarkupButtonAccessibilityIdentifier) for an archive that takes edits\n"
                + previewController.debugDescription)
        }
        screenTap(markup)
        let on = previewMarkupUndo.waitForExistence(timeout: 10)
        attachScreenshot("Markup on \(title)")
        XCTAssertTrue(on, "Markup did not come up (no Markup Undo)\n\(previewController.debugDescription)",
                      file: file, line: line)
        // Settled before the stroke: a drag while Markup's tools still slide in is lost. Settled: Markup's
        // Undo and the toggle (moved to the top bar) hold still over two polls in a row. One snapshot a
        // poll: element by element, a tool sliding in can be missing or doubled, and each read of Markup's
        // deep tree takes seconds. Not settled in time: logged, and the stroke goes ahead (its Undo check
        // below is the assertion).
        var last: [CGRect] = [], still = 0
        let settled = waitUntil(timeout: 10) {
            let frames = self.markupToolFrames()
            still = frames == last && frames.count == 2 && !frames.contains(where: \.isEmpty) ? still + 1 : 0
            last = frames
            return still >= 2
        }
        if !settled {
            print("drawInMarkup(\(title)): Markup's tools never held still in 10 s (Undo, toggle frames \(last)); "
                  + "drawing anyway")
        }
        // On the image from start to end: a stroke that starts off it draws nothing. The 96 pt images fill
        // the width on iPhone but show at about 2x in the middle of iPad's page (about 0.4-0.6 of it).
        screenPoint(previewPoint(0.45, 0.47)).press(forDuration: 0.1, thenDragTo: screenPoint(previewPoint(0.55, 0.53)),
                                                    withVelocity: .slow, thenHoldForDuration: 0.1)
        let drawn = waitUntil(timeout: 5) { self.previewMarkupUndo.exists && self.previewMarkupUndo.isEnabled }
        attachScreenshot("stroke on \(title)")
        XCTAssertTrue(drawn, "the stroke left Markup's Undo disabled\n\(previewController.debugDescription)",
                      file: file, line: line)
        screenTap(markup)
        let ended = previewMarkupUndo.waitForNonExistence(timeout: 10)
        attachScreenshot("Markup off on \(title)")
        XCTAssertTrue(ended, "toggling Markup off did not end it\n\(previewController.debugDescription)",
                      file: file, line: line)
    }

    /// Markup's Undo (`previewMarkupUndo`: a bar's button, or the palette's on iPad) and toggle frames, read
    /// from one snapshot of the preview; empty when the snapshot fails, one frame short when either isn't there.
    func markupToolFrames() -> [CGRect] {
        guard let shot = try? previewController.snapshot() else { return [] }
        var undo: CGRect?, toggle: CGRect?
        func walk(_ node: XCUIElementSnapshot, inBar: Bool) {
            let isUndo = Self.markupUndoInPalette ? node.identifier == Self.paletteUndoIdentifier
                : inBar && (node.identifier == "Undo" || node.label == "Undo")
            if undo == nil, node.elementType == .button, isUndo {
                undo = node.frame
            }
            if toggle == nil, node.identifier == "QLOverlayMarkupButtonAccessibilityIdentifier" {
                toggle = node.frame
            }
            node.children.forEach { walk($0, inBar: inBar || node.elementType == .navigationBar) }
        }
        walk(shot, inBar: false)
        // On iPad the preview's snapshot leaves PencilKit's palette out (iOS 27.2 sim: 20 nodes, 11 deep, no
        // Undo; its debugDescription has it): the palette's Undo by element query there.
        if undo == nil, Self.markupUndoInPalette, let palette = try? previewMarkupUndo.snapshot() {
            undo = palette.frame
        }
        return [undo, toggle].compactMap { $0 }
    }

    /// Polls `condition` every 0.25 s until it holds or `timeout` passes.
    func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.25)
        } while Date() < deadline
        return condition()
    }

    /// A quick swipe to the next page, through SpringBoard (see `screenTap`).
    func screenSwipeToNextPage() {
        screenPoint(previewPoint(0.85, 0.5)).press(forDuration: 0.05, thenDragTo: screenPoint(previewPoint(0.1, 0.5)),
                                                   withVelocity: .fast, thenHoldForDuration: 0)
    }

    /// The preview's close, through SpringBoard (see `screenTap`); a tap shows hidden bars first.
    func screenClosePreview(file: StaticString = #filePath, line: UInt = #line) {
        if !previewDoneButton.waitForExistence(timeout: 2) {
            screenTap(at: previewPoint(0.5, 0.5))
        }
        XCTAssertTrue(previewDoneButton.waitForExistence(timeout: 5), "no close on the preview\n\(debugDescription)",
                      file: file, line: line)
        screenTap(previewDoneButton)
        XCTAssertTrue(previewController.waitForNonExistence(timeout: 10),
                      "the preview did not close\n\(debugDescription)", file: file, line: line)
    }

    /// The preview bar titles seen over `seconds`, sampled every 0.2 s, repeats folded.
    func previewTitles(for seconds: TimeInterval) -> [String] {
        var titles: [String] = []
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            // One snapshot: element by element, a bar going away mid-query fails the test.
            var bars: [String] = []
            func walk(_ node: XCUIElementSnapshot) {
                if node.elementType == .navigationBar { bars.append(node.identifier) }
                node.children.forEach(walk)
            }
            if let shot = try? previewController.snapshot() { walk(shot) }
            for title in bars where titles.last != title {
                titles.append(title)
            }
            Thread.sleep(forTimeInterval: 0.2)
        }
        return titles
    }
}
