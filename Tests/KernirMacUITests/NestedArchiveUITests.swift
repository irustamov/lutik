import XCTest

/// Nested archives (#6 S3): an archive inside the archive opens in Lutik, in a window of its own whose
/// subtitle names the archive it came out of.
final class NestedArchiveUITests: KernirMacUITestCase {
    /// zip-in-zip.zip's archives/inner.zip: its context menu has Open With Default App (not clicked: that
    /// would launch another app), and a double-click opens it in a second Lutik window whose subtitle reads
    /// "ZIP · … — in “zip-in-zip.zip”".
    func testDoubleClickInnerZipOpensSecondWindowNamingParent() throws {
        try openFixture("nested/zip-in-zip.zip")
        let folder = app.row("archives")
        waitForArchive(folder)
        folder.expand()
        let inner = app.row("inner.zip")
        XCTAssertTrue(inner.waitForExistence(timeout: 5), "no inner.zip row\n\(app.debugDescription)")

        inner.select()
        inner.nameCenter.rightClick()
        let item = app.menuItems.matching(NSPredicate(format: "title == %@", "Open With Default App")).firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5), "no Open With Default App in the context menu\n\(app.debugDescription)")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(item.waitForNonExistence(timeout: 5), "the context menu stayed open")

        let before = app.windows.count
        inner.nameCenter.doubleClick()
        let opened = expectation(for: NSPredicate(format: "count > %d", before), evaluatedWith: app.windows)
        wait(for: [opened], timeout: 20)
        XCTAssertTrue(app.text(containing: "in “zip-in-zip.zip”").waitForExistence(timeout: 10),
                      "no subtitle naming the outer archive\n\(app.debugDescription)")

        // A third level: deeper/level3.zip inside the second window opens a third, naming inner.zip.
        let deeper = app.row("deeper")
        XCTAssertTrue(deeper.waitForExistence(timeout: 10), "no deeper row in the second window\n\(app.debugDescription)")
        deeper.expand()
        let level3 = app.row("level3.zip")
        XCTAssertTrue(level3.waitForExistence(timeout: 5), "no level3.zip row\n\(app.debugDescription)")
        let second = app.windows.count
        level3.select()
        level3.nameCenter.doubleClick()
        let third = expectation(for: NSPredicate(format: "count > %d", second), evaluatedWith: app.windows)
        wait(for: [third], timeout: 20)
        XCTAssertTrue(app.text(containing: "in “inner.zip”").waitForExistence(timeout: 10),
                      "no subtitle naming the second level\n\(app.debugDescription)")
    }

    /// encrypted-inner.zip's secret/inner.zip is an AES ZIP: its window asks for its own password with the
    /// usual sheet ("kernir"), then lists its files.
    func testEncryptedInnerArchiveAsksForItsPassword() throws {
        try openFixture("nested/encrypted-inner.zip")
        let folder = app.row("secret")
        waitForArchive(folder)
        folder.expand()
        let inner = app.row("inner.zip")
        XCTAssertTrue(inner.waitForExistence(timeout: 5), "no inner.zip row\n\(app.debugDescription)")
        inner.select()
        inner.nameCenter.doubleClick()

        let field = app.sheets.secureTextFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 20), "no password sheet\n\(app.debugDescription)")
        field.click()
        field.typeText("kernir")
        app.sheets.buttons["Open"].click()
        XCTAssertTrue(app.row("hello.txt").waitForExistence(timeout: 10),
                      "the inner archive did not open\n\(app.debugDescription)")
        XCTAssertTrue(field.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.text(containing: "in “encrypted-inner.zip”").waitForExistence(timeout: 10),
                      "no subtitle naming the outer archive\n\(app.debugDescription)")
    }
}

private extension XCUIElement {
    /// The middle of a row's Name text, for clicks (see `select()` on hittability).
    var nameCenter: XCUICoordinate {
        let name = cells.firstMatch.staticTexts.firstMatch
        return (name.exists ? name : self).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
    }
}
