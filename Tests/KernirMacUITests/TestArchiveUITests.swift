import AppKit
import XCTest

/// File > Test Archive on a damaged archive, and the Info popover's SHA-256 row.
final class TestArchiveUITests: KernirMacUITestCase {
    /// corrupt/bad-crc.zip: the result sheet lists the damaged docs/notes.txt; Extract Undamaged Items… and the
    /// sheet's buttons are there, hittable and apart; Esc closes the sheet.
    func testDamagedArchiveSheetListsTheDamagedItem() throws {
        try openFixture("corrupt/bad-crc.zip")
        waitForArchive(app.row("hello.txt"), timeout: 30)

        app.openMenu("File", item: "Test Archive").click()
        let sheet = app.sheets.firstMatch
        let damaged = sheet.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "docs/notes.txt")).firstMatch
        let damagedText = sheet.staticTexts
            .matching(NSPredicate(format: "value CONTAINS %@", "docs/notes.txt")).firstMatch
        let extractUndamaged = sheet.buttons["Extract Undamaged Items…"]
        XCTAssertTrue(extractUndamaged.waitForExistence(timeout: 30), "no result sheet with Extract Undamaged Items…\n\(app.debugDescription)")
        XCTAssertTrue(damaged.exists || damagedText.exists, "the sheet doesn't list docs/notes.txt\n\(sheet.debugDescription)")

        var buttons = [extractUndamaged, sheet.buttons["Copy Report"], sheet.buttons["OK"]]
        let selectInWindow = sheet.buttons["Select in Window"]
        if selectInWindow.exists { buttons.append(selectInWindow) }
        for button in buttons {
            XCTAssertTrue(button.exists, "\(button) is missing\n\(sheet.debugDescription)")
            XCTAssertTrue(button.isHittable, "\(button) isn't hittable")
            XCTAssertTrue(sheet.frame.contains(button.frame), "\(button) is outside the sheet: \(button.frame) in \(sheet.frame)")
        }
        for (index, button) in buttons.enumerated() {
            for other in buttons[(index + 1)...] {
                XCTAssertFalse(button.frame.intersects(other.frame),
                               "\(button.label) \(button.frame) overlaps \(other.label) \(other.frame)")
            }
        }

        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5), "Esc left the result sheet open")
    }

    /// Get Info: SHA-256 → Calculate shows the file's 64-hex hash; Copy SHA-256 puts exactly that on the pasteboard.
    func testInfoCalculatesAndCopiesTheSHA256() throws {
        let archive = try openFixture("corrupt/bad-crc.zip")
        let expected = try Self.sha256(of: archive)
        waitForArchive(app.footer, timeout: 30)
        let savedString = NSPasteboard.general.string(forType: .string)
        defer {
            NSPasteboard.general.clearContents()
            if let savedString { NSPasteboard.general.setString(savedString, forType: .string) }
        }
        NSPasteboard.general.clearContents()

        app.typeKey("i", modifierFlags: .command)
        let popover = app.popovers.firstMatch
        XCTAssertTrue(popover.waitForExistence(timeout: 5), "no Info popover\n\(app.debugDescription)")
        let calculate = popover.buttons["Calculate"]
        XCTAssertTrue(calculate.waitForExistence(timeout: 5), "no Calculate button\n\(popover.debugDescription)")
        calculate.click()

        let hash = popover.staticTexts.matching(NSPredicate(format: "value MATCHES %@", "^[0-9a-f]{64}$")).firstMatch
        XCTAssertTrue(hash.waitForExistence(timeout: 30), "no SHA-256 shown\n\(popover.debugDescription)")
        XCTAssertEqual(hash.value as? String, expected)

        let copy = popover.buttons["Copy SHA-256"]
        XCTAssertTrue(copy.waitForExistence(timeout: 5), "no Copy SHA-256 button\n\(popover.debugDescription)")
        copy.click()
        let deadline = Date().addingTimeInterval(5)
        while NSPasteboard.general.string(forType: .string) == nil, Date() < deadline {
            _ = copy.waitForNonExistence(timeout: 0.2)
        }
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), expected)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(popover.waitForNonExistence(timeout: 5))
    }
}
