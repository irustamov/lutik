import CryptoKit
import XCTest

/// Test Archive from the title menu of a pushed level, and the Info sheet's SHA-256. The fixture is a fresh
/// copy of corrupt/bad-crc.zip (docs/notes.txt fails its CRC), opened through the fixture hook.
@MainActor
final class TestArchiveUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    /// In docs (a pushed level), the title menu's Test Archive shows the damage list with notes.txt; after Done,
    /// Info's SHA-256 > Calculate shows the file's hash.
    func testTestArchiveOnAPushedLevelAndInfoHash() throws {
        let copy = try QAFixtures.freshCopy(of: "corrupt/bad-crc.zip", prefix: "TestArchive")
        addTeardownBlock { try? FileManager.default.removeItem(at: copy) }
        let expected = SHA256.hash(data: try Data(contentsOf: copy)).map { String(format: "%02x", $0) }.joined()
        let app = XCUIApplication()
        app.launchOpening(fileAt: copy)
        let docs = app.row("docs")
        app.waitForArchive(docs)
        docs.tap()
        XCTAssertTrue(app.row("docs/notes.txt").waitForExistence(timeout: 5), "docs didn't open\n\(app.debugDescription)")

        let title = app.titleMenu("docs")
        XCTAssertTrue(title.waitForExistence(timeout: 5), "no title menu on docs\n\(app.debugDescription)")
        title.tap()
        let test = app.buttons["Test Archive"].firstMatch
        if !test.waitForExistence(timeout: 3) {
            // iPad's browser-style bar: a tap on a short title's text opens nothing; its chevron, just after, does.
            title.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: title.frame.width + 14, dy: title.frame.height / 2)).tap()
        }
        XCTAssertTrue(test.waitForExistence(timeout: 5), "no Test Archive in docs' title menu\n\(app.debugDescription)")
        XCTAssertTrue(test.isEnabled, "Test Archive is off on docs")
        test.tap()

        // The damage row reads the full path; the browser row behind the sheet is identified by it instead.
        let damaged = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@ AND identifier != %@", "docs/notes.txt", "docs/notes.txt"))
            .firstMatch
        let done = app.navigationBars.buttons["Done"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 20), "no result sheet\n\(app.debugDescription)")
        XCTAssertTrue(damaged.waitForExistence(timeout: 5), "the damage list doesn't show notes.txt\n\(app.debugDescription)")
        app.attachScreenshot("Test Archive on docs")
        done.tap()
        XCTAssertTrue(done.waitForNonExistence(timeout: 5), "the result sheet stayed up")

        app.tapInfo()
        let calculate = app.buttons["Calculate"].firstMatch
        XCTAssertTrue(calculate.waitForExistence(timeout: 5), "no Calculate in Info\n\(app.debugDescription)")
        calculate.tap()
        // The hash is its own text, or (as for `infoRow`) merged into the row's one element ("SHA-256, <hash>").
        let separate = app.staticTexts.matching(NSPredicate(format: "label MATCHES %@", "^[0-9a-f]{64}$")).firstMatch
        let merged = app.descendants(matching: .any).matching(NSPredicate(format: "label ENDSWITH %@", expected)).firstMatch
        let found = app.waitForAny([separate, merged], timeout: 30)
        XCTAssertNotNil(found, "no SHA-256 in Info\n\(app.debugDescription)")
        if found == 0 { XCTAssertEqual(separate.label, expected) }
    }
}
