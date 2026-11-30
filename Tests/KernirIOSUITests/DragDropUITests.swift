import XCTest

/// Drag and drop within the app. Drops from Files can't be scripted (XCUITest can't arrange
/// Split View with Files); `DragDropTests` feeds the same handler real item providers.
@MainActor
final class DragDropUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    /// A row dropped onto a folder row of the same archive moves into that folder: it leaves the level,
    /// the folder lists it, and Save shows. The 0.5 s hold stays under UIKit's spring delay, so the drop
    /// lands on the docs row itself; spring loading is covered by testHeldDragSpringsFolderOpenAndDropsIn.
    /// The finger rests on the folder before it lifts, as a hand does. On the iPhone the press brings up the
    /// context menu and the drag only begins once the finger has moved on, so a release the instant it
    /// arrives (XCUITest's own drag) can beat the folder's move proposal: the one before it, over the row's
    /// own level (refused), is still in effect and the drop is cancelled.
    func testDroppingRowOntoFolderMovesItIn() {
        let app = XCUIApplication()
        app.launchOpening(fixture: "zip/deflate.zip")
        let row = app.row("hello.txt")
        app.waitForArchive(row)
        let docs = app.row("docs")

        row.press(forDuration: 1.0, thenDragTo: docs, withVelocity: .default, thenHoldForDuration: 0.5)

        XCTAssertTrue(app.buttons["Save"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(app.alerts.firstMatch.exists, app.alerts.firstMatch.debugDescription)
        XCTAssertFalse(row.exists)
        if docs.exists { docs.tap() }
        XCTAssertTrue(app.row("docs/hello.txt").waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.row("docs/readme.md").exists)
    }

    /// A drag held on a folder row springs the folder open (the list's spring loading), and the drop then
    /// lands in the opened folder: the level on screen is empty-dir, it lists hello.txt, Save shows.
    /// An empty folder, so nothing in the opened level lies under the finger: over docs the drop would go
    /// into docs/nested, its first row, sitting where the docs row was.
    /// The press lifts the row through the context menu, as in `testDroppingRowOntoFolderMovesItIn`.
    func testHeldDragSpringsFolderOpenAndDropsIn() {
        let app = XCUIApplication()
        app.launchOpening(fixture: "zip/deflate.zip")
        let row = app.row("hello.txt")
        app.waitForArchive(row)
        let folder = app.row("empty-dir")

        row.press(forDuration: 1.0, thenDragTo: folder, withVelocity: .slow, thenHoldForDuration: 2)

        XCTAssertTrue(app.navigationBars["empty-dir"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.row("empty-dir/hello.txt").waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.buttons["Save"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(app.alerts.firstMatch.exists, app.alerts.firstMatch.debugDescription)
    }

    /// Rows are drag sources now, but a long press without moving still opens the context menu.
    func testLongPressStillOpensContextMenu() {
        let app = XCUIApplication()
        app.launchOpening(fixture: "zip/deflate.zip")
        let row = app.row("hello.txt")
        app.waitForArchive(row)

        row.press(forDuration: 1.2)

        for action in ["Preview", "Extract To…", "Share", "Delete"] {
            XCTAssertTrue(app.collectionViews.buttons[action].waitForExistence(timeout: 5), action)
        }
        XCTAssertFalse(app.buttons["Save"].exists)
    }
}
