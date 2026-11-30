import XCTest

/// Test Archive's Extract Undamaged Items… on iPhone and iPad with the real Files folder picker (no
/// `-KernirExtractDestination` hook): the picker comes up from the result sheet's dismissal
/// (`ArchiveTestSheetPresenter`'s onDismiss), and once it has gone the level's picker state is reset, so
/// the next picker on that level (Extract To…, the next Extract Undamaged Items…) opens too.
/// The fixture is a fresh copy of corrupt/bad-crc.zip (docs/notes.txt fails its CRC), which the fixture
/// hook copies into the app's Documents, read here next to this runner's container (simulator only) to
/// check that a cancel writes nothing.
/// No test picks a folder: in the folder picker (iPhone Air, iOS 27.2 simulator, 2026-11-17) the app's own
/// folder under On My iPhone doesn't open on a tap, a tap on its name or a double tap (its long-press menu
/// has no Open), and no other location there can be picked, so a pick's extraction isn't UI-tested here.
@MainActor
final class ExtractUndamagedUITests: XCTestCase {
    private var app: XCUIApplication!
    /// The open archive's name without its extension: the root level's title.
    private var archiveName = ""

    override func setUp() {
        continueAfterFailure = false
    }

    /// Result sheet > Extract Undamaged Items… brings up the Files picker in folder mode; Cancel writes
    /// nothing and shows no alert; then Extract To… on the same level brings its picker up, and so does
    /// a second Extract Undamaged Items… after testing again.
    /// Mutants: no picker after the sheet goes (presented while the sheet is still up); `isImporting`
    /// left set after Cancel (the next picker never comes); the request left behind by Cancel.
    func testCancelledPickerLeavesTheNextPickersWorking() throws {
        let archive = try open("xu-cancel")
        let documents = try appDocuments(holding: archive)
        let before = try names(in: documents)

        extractUndamagedFromResult()
        XCTAssertTrue(app.pickerOffersNewFolder(),
                      "Extract Undamaged Items… didn't bring the folder picker\n\(app.debugDescription)")
        app.cancelPicker()
        XCTAssertFalse(app.alerts.firstMatch.waitForExistence(timeout: 2), "an alert after Cancel\n\(app.debugDescription)")
        XCTAssertEqual(try names(in: documents), before)

        app.extractTo()
        XCTAssertTrue(app.filesPicker.waitForExistence(timeout: 10),
                      "Extract To…'s picker didn't come up after the cancelled one\n\(app.debugDescription)")
        app.cancelPicker()

        extractUndamagedFromResult()
        XCTAssertTrue(app.filesPicker.waitForExistence(timeout: 10),
                      "the second Extract Undamaged Items… brought no picker\n\(app.debugDescription)")
        app.cancelPicker()
        XCTAssertFalse(app.alerts.firstMatch.waitForExistence(timeout: 2), "an alert after Cancel\n\(app.debugDescription)")
        XCTAssertEqual(try names(in: documents), before)
    }

    // MARK: - Helpers

    /// Launches on a fresh, uniquely named copy of corrupt/bad-crc.zip (prefix `prefix`), which the fixture
    /// hook copies into the app's Documents and opens. Returns the runner's copy.
    private func open(_ prefix: String) throws -> URL {
        let copy = try QAFixtures.freshCopy(of: "corrupt/bad-crc.zip", prefix: prefix)
        addTeardownBlock { try? FileManager.default.removeItem(at: copy) }
        archiveName = copy.deletingPathExtension().lastPathComponent
        app = XCUIApplication()
        app.launchOpening(fileAt: copy)
        app.waitForArchive(app.row("hello.txt"))
        return copy
    }

    /// The title menu's Test Archive, then the result sheet's Extract Undamaged Items….
    private func extractUndamagedFromResult(file: StaticString = #filePath, line: UInt = #line) {
        let title = app.titleMenu(archiveName)
        XCTAssertTrue(title.waitForExistence(timeout: 5), "no title menu\n\(app.debugDescription)", file: file, line: line)
        title.tap()
        let test = app.buttons["Test Archive"].firstMatch
        XCTAssertTrue(test.waitForExistence(timeout: 5), "no Test Archive in the title menu\n\(app.debugDescription)",
                      file: file, line: line)
        test.tap()
        let extract = app.buttons["Extract Undamaged Items…"].firstMatch
        XCTAssertTrue(extract.waitForExistence(timeout: 20), "no result sheet with Extract Undamaged Items…\n"
                      + app.debugDescription, file: file, line: line)
        XCTAssertTrue(extract.isEnabled, "Extract Undamaged Items… is off\n\(app.debugDescription)", file: file, line: line)
        extract.tap()
        XCTAssertTrue(extract.waitForNonExistence(timeout: 5), "the result sheet stayed up", file: file, line: line)
    }

    /// The app's Documents, on the simulator: the data container next to this runner's whose Documents
    /// holds the fixture hook's copy of `archive`.
    private func appDocuments(holding archive: URL) throws -> URL {
        let containers = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).deletingLastPathComponent()
        for container in try FileManager.default.contentsOfDirectory(at: containers, includingPropertiesForKeys: nil) {
            let documents = container.appendingPathComponent("Documents", isDirectory: true)
            if FileManager.default.fileExists(atPath: documents.appendingPathComponent(archive.lastPathComponent).path) {
                return documents
            }
        }
        XCTFail("no app container holds \(archive.lastPathComponent) next to \(containers.path)")
        throw CocoaError(.fileNoSuchFile)
    }

    private func names(in folder: URL) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: folder.path))
    }
}
