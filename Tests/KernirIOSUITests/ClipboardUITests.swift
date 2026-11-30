import UIKit
import UniformTypeIdentifiers
import XCTest

/// Copy and Paste in the folder screen.
@MainActor
final class ClipboardUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    /// A long press on the list's empty space, below the rows, shows Paste in the edit menu, as ＋ does:
    /// the system's paste command, whose items UIKit hands over (a pasteboard read of our own is refused
    /// on the simulator), so a copy pastes into another folder.
    func testLongPressBelowRowsOffersPaste() {
        let app = XCUIApplication()
        app.launchOpening(fixture: "zip/deflate.zip")
        let row = app.row("hello.txt")
        app.waitForArchive(row)

        app.menuButton("Copy", afterPressing: row).tap()
        XCTAssertTrue(app.staticTexts["Copying…"].waitForNonExistence(timeout: 10))
        app.row("docs").tap()
        XCTAssertTrue(app.row("docs/notes.txt").waitForExistence(timeout: 5))

        // Well below the fixture's few rows, above the bottom bar.
        let list = app.collectionViews.firstMatch
        list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75)).press(forDuration: 1.2)
        let paste = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "Paste")).firstMatch
        XCTAssertTrue(paste.waitForExistence(timeout: 5), "the empty-space menu offers Paste")
        XCTAssertTrue(paste.isEnabled)
        paste.tap()
        XCTAssertTrue(app.row("docs/hello.txt").waitForExistence(timeout: 10),
                      "no pasted hello.txt\n\(app.alerts.firstMatch.debugDescription)")
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    /// ⌘V pastes the items the system hands over (`paste(itemProviders:)`) into the folder on screen.
    func testCommandVPastes() {
        let app = XCUIApplication()
        app.launchOpening(fixture: "zip/deflate.zip")
        let row = app.row("hello.txt")
        app.waitForArchive(row)

        app.menuButton("Copy", afterPressing: row).tap()
        XCTAssertTrue(app.staticTexts["Copying…"].waitForNonExistence(timeout: 10))
        app.row("docs").tap()
        XCTAssertTrue(app.row("docs/notes.txt").waitForExistence(timeout: 5))
        app.pressKeyAfterLaunch("v", modifierFlags: .command)
        XCTAssertTrue(app.row("docs/hello.txt").waitForExistence(timeout: 10),
                      "⌘V did not paste\n\(app.alerts.firstMatch.debugDescription)")
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    /// ⌘V pastes image data another app copied (this runner is another process), as "Image.png", and the
    /// system asks nothing: no "Allow Paste", on the springboard or in the app. Like every ⌘V test it needs
    /// the simulator's hardware keyboard connected (I/O > Keyboard > Connect Hardware Keyboard); `typeKey`
    /// is a hardware key event, and the other ⌘ tests rely on the same setting.
    func testCommandVPastesImageFromAnotherApp() {
        copyImageAsAnotherApp()
        let app = launchDeflate()
        app.pressKeyAfterLaunch("v", modifierFlags: .command)

        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        XCTAssertFalse(springboard.buttons["Allow Paste"].waitForExistence(timeout: 3), "the system asked to paste")
        XCTAssertFalse(app.buttons["Allow Paste"].exists, "the system asked to paste")
        XCTAssertTrue(app.row("Image.png").waitForExistence(timeout: 20),
                      "⌘V did not paste Image.png\n\(app.alerts.firstMatch.debugDescription)")
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    /// ＋ > Paste is the system paste control (PasteButton): image data another app copied pastes, with no
    /// paste prompt, as "Image.png".
    func testAddMenuPastesImageFromAnotherApp() {
        copyImageAsAnotherApp()
        let app = launchDeflate()

        let paste = addMenuPaste(in: app)
        XCTAssertTrue(paste.isEnabled, "Paste is enabled for an image")
        paste.tap()
        XCTAssertTrue(app.row("Image.png").waitForExistence(timeout: 20),
                      "no pasted Image.png\n\(app.alerts.firstMatch.debugDescription)")
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        XCTAssertFalse(springboard.buttons["Allow Paste"].exists, "the system asked to paste")
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    /// ＋ > Paste pastes a copy into the folder on screen, under the copied item's name.
    func testAddMenuPastesCopy() {
        let app = launchDeflate()
        app.menuButton("Copy", afterPressing: app.row("hello.txt")).tap()
        XCTAssertTrue(app.staticTexts["Copying…"].waitForNonExistence(timeout: 10))
        app.row("docs").tap()
        XCTAssertTrue(app.row("docs/notes.txt").waitForExistence(timeout: 5))

        let paste = addMenuPaste(in: app)
        XCTAssertTrue(paste.isEnabled, "Paste is enabled for a copy")
        paste.tap()
        XCTAssertTrue(app.row("docs/hello.txt").waitForExistence(timeout: 10),
                      "no pasted hello.txt\n\(app.alerts.firstMatch.debugDescription)")
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    /// ＋ > Paste moves a cut item (the Lutik item only) into the folder on screen.
    func testAddMenuPastesCut() {
        let app = launchDeflate()
        app.menuButton("Cut", afterPressing: app.row("hello.txt")).tap()
        app.row("docs").tap()
        XCTAssertTrue(app.row("docs/notes.txt").waitForExistence(timeout: 5))

        let paste = addMenuPaste(in: app)
        XCTAssertTrue(paste.isEnabled, "Paste is enabled for a cut")
        paste.tap()
        XCTAssertTrue(app.row("docs/hello.txt").waitForExistence(timeout: 10),
                      "the cut did not move\n\(app.alerts.firstMatch.debugDescription)")
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    /// With nothing on the pasteboard ＋ > Paste is there, dimmed.
    func testAddMenuPasteDisabledWhenEmpty() {
        UIPasteboard.general.items = []
        let app = launchDeflate()
        XCTAssertFalse(addMenuPaste(in: app).isEnabled)
    }

    // MARK: - Helpers

    /// Puts a PNG on the pasteboard from this runner, which is another process to the app: an image copied
    /// in another app.
    private func copyImageAsAnotherApp() {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 40)).image { context in
            UIColor.systemPink.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 40))
        }
        UIPasteboard.general.setItems([[UTType.png.identifier: image.pngData()!]])
    }

    private func launchDeflate() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchOpening(fixture: "zip/deflate.zip")
        app.waitForArchive(app.row("hello.txt"))
        return app
    }

    /// Opens ＋ and returns its menu's Paste.
    private func addMenuPaste(in app: XCUIApplication, file: StaticString = #filePath,
                              line: UInt = #line) -> XCUIElement {
        app.toolbars.buttons["Add"].tap()
        XCTAssertTrue(app.buttons["New Folder"].waitForExistence(timeout: 5), "no ＋ menu", file: file, line: line)
        let paste = app.buttons.matching(NSPredicate(format: "label IN %@", ["Paste", "(Paste)"])).firstMatch
        if !paste.waitForExistence(timeout: 5) {
            print("MENUDIAG no Paste in ＋:\n\(app.debugDescription)")
            XCTFail("no Paste in ＋'s menu", file: file, line: line)
        }
        return paste
    }
}

extension XCUIApplication {
    /// Long-presses `element` and returns its menu's `action` button, looked up app-wide: the menu's container
    /// differs between iPhone and iPad.
    func menuButton(_ action: String, afterPressing element: XCUIElement,
                    file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        element.press(forDuration: 1.2)
        let button = buttons[action].firstMatch
        if !button.waitForExistence(timeout: 5) {
            print("MENUDIAG no \(action):\n\(debugDescription)")
            XCTFail("no \(action) in the menu", file: file, line: line)
        }
        return button
    }
}
