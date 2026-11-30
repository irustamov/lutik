import XCTest

/// Nested archives (#6): an archive inside the open archive opens full screen over it, as an untitled
/// copy; its leading Done (`nestedDone`) closes it, and asks first when it holds unsaved edits.
/// Fixture: nested/zip-in-zip.zip holds archives/inner.zip (deeper/level3.zip, docs, hello.txt).
@MainActor
final class NestedArchiveUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    /// A tap on archives/inner.zip opens it: its rows, its title, and Done back to the parent's folder.
    func testOpensNestedArchiveAndDoneReturns() {
        let app = XCUIApplication()
        let inner = app.openArchivesFolder()

        inner.tap()
        app.assertNestedOpen()
        XCTAssertTrue(app.row("deeper").exists, app.debugDescription)
        XCTAssertFalse(inner.exists, "the parent's row shows through the nested archive")
        app.assertNestedTitle()

        app.nestedDone.tap()
        XCTAssertTrue(inner.waitForExistence(timeout: 10), "Done did not go back\n\(app.debugDescription)")
        XCTAssertFalse(app.row("hello.txt").exists)
        XCTAssertFalse(app.nestedDone.exists)
        XCTAssertFalse(app.alerts.firstMatch.exists, app.alerts.firstMatch.debugDescription)
    }

    /// An edit makes Done ask. Cancel keeps the nested archive open with its edit; Save… goes through
    /// the save options sheet to the Files picker, whose Cancel keeps it open too; Don't Save closes it.
    func testNestedEditDoneAskThenSaveShowsPicker() {
        let app = XCUIApplication()
        let inner = app.openArchivesFolder()
        inner.tap()
        app.assertNestedOpen()

        let hello = app.row("hello.txt")
        app.deleteBySwiping(hello)
        XCTAssertTrue(hello.waitForNonExistence(timeout: 5), app.debugDescription)

        // Done asks; Cancel stays in the nested archive, edit kept.
        app.nestedDone.tap()
        var alert = app.doneAlert()
        alert.buttons["Cancel"].firstMatch.tap()
        XCTAssertTrue(alert.waitForNonExistence(timeout: 5), "the Done alert stayed up")
        XCTAssertTrue(app.nestedDone.exists, "Cancel closed the nested archive\n\(app.debugDescription)")
        XCTAssertTrue(app.row("docs").exists)
        XCTAssertFalse(hello.exists, "Cancel dropped the edit")
        XCTAssertFalse(inner.exists)

        // Save…: the save options sheet, then the Files picker; cancelling it stays here.
        app.nestedDone.tap()
        alert = app.doneAlert()
        alert.buttons["Save…"].firstMatch.tap()
        let save = app.saveOptionsButton("Save")
        XCTAssertTrue(save.waitForExistence(timeout: 10), "no save options sheet\n\(app.debugDescription)")
        app.attachScreenshot("Nested Done, Save… options sheet")
        XCTAssertTrue(save.isEnabled)
        save.tap()
        XCTAssertTrue(app.filesPicker.waitForExistence(timeout: 20),
                      "the file mover did not come up\n\(app.debugDescription)")
        app.cancelPicker()
        XCTAssertTrue(app.nestedDone.waitForExistence(timeout: 5),
                      "cancelling the picker closed the nested archive\n\(app.debugDescription)")
        XCTAssertFalse(app.alerts.firstMatch.exists, app.alerts.firstMatch.debugDescription)
        XCTAssertTrue(app.row("docs").exists)
        XCTAssertFalse(hello.exists)
        XCTAssertFalse(inner.exists)

        // Don't Save drops the edit and goes back to the parent.
        app.nestedDone.tap()
        alert = app.doneAlert()
        alert.buttons["Don't Save"].firstMatch.tap()
        XCTAssertTrue(inner.waitForExistence(timeout: 10), "Don't Save did not go back\n\(app.debugDescription)")
        XCTAssertFalse(app.nestedDone.exists)
    }

    /// The context menu of an archive entry has Open (above Preview), which opens it as a tap does.
    func testContextMenuOpensNestedArchive() {
        let app = XCUIApplication()
        let inner = app.openArchivesFolder()

        inner.press(forDuration: 1.2)
        let open = app.collectionViews.buttons["Open"]
        XCTAssertTrue(open.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.collectionViews.buttons["Preview"].exists, "no Preview next to Open")
        open.tap()
        app.assertNestedOpen()

        // No edits: Done closes without asking.
        app.nestedDone.tap()
        XCTAssertTrue(inner.waitForExistence(timeout: 10), "Done did not go back\n\(app.debugDescription)")
    }
}

extension XCUIApplication {
    /// The nested archive's leading Done.
    var nestedDone: XCUIElement { buttons["nestedDone"].firstMatch }

    /// Opens nested/zip-in-zip.zip and its archives folder; returns the archives/inner.zip row.
    func openArchivesFolder(file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        launchOpening(fixture: "nested/zip-in-zip.zip")
        let archives = row("archives")
        waitForArchive(archives, file: file, line: line)
        XCTAssertTrue(row("readme.txt").exists, debugDescription, file: file, line: line)
        archives.tap()
        let inner = row("archives/inner.zip")
        XCTAssertTrue(inner.waitForExistence(timeout: 5), debugDescription, file: file, line: line)
        return inner
    }

    /// inner.zip is up: its root rows, and Done in place of Back.
    func assertNestedOpen(file: StaticString = #filePath, line: UInt = #line) {
        // The copy is extracted first, under a progress sheet when that takes a while.
        waitForArchive(row("hello.txt"), timeout: 20, file: file, line: line)
        XCTAssertTrue(row("docs").exists, debugDescription, file: file, line: line)
        XCTAssertTrue(nestedDone.waitForExistence(timeout: 5), "no nestedDone\n\(debugDescription)",
                      file: file, line: line)
    }

    /// The nested archive is titled "inner", its extension hidden as every iOS archive's title is
    /// (`UIDocument.localizedName`; "hello.txt.gz" is titled "hello.txt").
    func assertNestedTitle(file: StaticString = #filePath, line: UInt = #line) {
        let bar = navigationBars["inner"].firstMatch
        let text = navigationBars.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "inner")).firstMatch
        XCTAssertNotNil(waitForAny([bar, text], timeout: 5),
                        "the nested archive is not titled inner\n\(debugDescription)", file: file, line: line)
    }

    /// Waits for Done's alert ("Do you want to save the changes made to …?") and returns it.
    func doneAlert(file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let alert = alerts.matching(NSPredicate(format: "label BEGINSWITH %@",
                                                "Do you want to save the changes made to")).firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 5), "no Done alert\n\(debugDescription)", file: file, line: line)
        for name in ["Save…", "Don't Save", "Cancel"] {
            XCTAssertTrue(alert.buttons[name].firstMatch.exists, "no \(name) in the Done alert\n\(alert.debugDescription)",
                          file: file, line: line)
        }
        return alert
    }
}
