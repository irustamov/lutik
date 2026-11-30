import UIKit
import XCTest

/// Copy and Paste across apps, through the real pasteboard server: an image copied in Photos pastes into an
/// archive, a folder copied in Lutik pastes into Files. They drive other apps whose UI changes between iOS
/// releases, so they run only with `KERNIR_CROSSAPP_TESTS=1` in the runner's environment
/// (`TEST_RUNNER_KERNIR_CROSSAPP_TESTS=1 xcodebuild test-without-building …`). The simulator needs a photo
/// (`xcrun simctl addmedia <udid> <jpg>`).
@MainActor
final class CrossAppClipboardUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
        try XCTSkipUnless(ProcessInfo.processInfo.environment["KERNIR_CROSSAPP_TESTS"] == "1",
                          "cross-app clipboard tests run with KERNIR_CROSSAPP_TESTS=1")
    }

    /// A photo copied in Photos pastes as an image row, through the system's paste command (the empty-space
    /// menu), with no paste prompt: under its file's name (iOS 27's Photos hands over "IMG_0002.jpeg"), or as
    /// "Image.<ext>" when it is image data with no name.
    func testPhotoCopiedInPhotosPastesAsImage() throws {
        guard copyFirstPhoto() else { return }
        let app = XCUIApplication()
        app.launchOpening(fixture: "zip/deflate.zip")
        app.waitForArchive(app.row("hello.txt"))
        pasteFromEmptySpace(in: app)

        let image = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier MATCHES[c] %@", #"(Image|IMG_\d+)( \d+)?\.(jpe?g|heic|png|tiff?|gif)"#)).firstMatch
        guard image.waitForExistence(timeout: 20) else { return fail("no image row after Paste", app: app) }
        XCTAssertFalse(app.alerts.firstMatch.exists, app.alerts.firstMatch.label)
    }

    /// A folder copied in Lutik pastes into Files (On My iPhone / iPad) as a folder, and as nothing else: the
    /// Lutik item, an item of its own on the pasteboard, adds no file.
    func testFolderCopiedInLutikPastesInFiles() {
        let app = XCUIApplication()
        app.launchOpening(fixture: "zip/deflate.zip")
        let row = app.row("docs")
        app.waitForArchive(row)
        app.menuButton("Copy", afterPressing: row).tap()
        XCTAssertTrue(app.staticTexts["Copying…"].waitForNonExistence(timeout: 10))
        print("CROSSAPP pasteboard after Lutik Copy: \(UIPasteboard.general.types(forItemSet: nil) ?? [])")

        guard let files = openOnMyDevice() else { return }
        // A "docs" left from an earlier run makes Files' paste add nothing: start without one.
        deleteItems(Self.docsPattern, in: files)
        let before = Set(files.cells.allElementsBoundByIndex.map(\.label))
        guard pasteInFiles(files) else { return }

        guard items(Self.docsPattern, in: files).firstMatch.waitForExistence(timeout: 20) else {
            return fail("no docs folder in Files after Paste", app: files)
        }
        // Anything else the paste added shows up by now.
        _ = files.cells.element(boundBy: before.count + 1).waitForExistence(timeout: 5)
        let added = Set(files.cells.allElementsBoundByIndex.map(\.label)).subtracting(before)
        print("CROSSAPP Files' paste added: \(added)")
        if added.count != 1 { fail("Files' paste added \(added), not the docs folder only", app: files) }
        deleteItems(Self.docsPattern, in: files)
    }

    /// A file copied in Files pastes into an archive through ＋'s system paste control (`PasteButton`), with no
    /// paste prompt. Lutik copies hello.txt into Files first. Its name can't come along: Files' Copy puts the
    /// file on the pasteboard as plain text (and a private Files type) with no name, and the control hands
    /// over the text unnamed, so it adds as "Pasted Text.txt".
    func testFileCopiedInFilesPastesAsText() {
        let app = XCUIApplication()
        app.launchOpening(fixture: "zip/deflate.zip")
        let row = app.row("hello.txt")
        app.waitForArchive(row)
        app.menuButton("Copy", afterPressing: row).tap()
        XCTAssertTrue(app.staticTexts["Copying…"].waitForNonExistence(timeout: 10))

        guard let files = openOnMyDevice() else { return }
        deleteItems(Self.helloPattern, in: files)
        guard pasteInFiles(files) else { return }
        let file = items(Self.helloPattern, in: files).firstMatch
        guard file.waitForExistence(timeout: 20) else { return fail("no hello.txt in Files after Paste", app: files) }
        file.press(forDuration: 1.5)
        let copy = files.buttons["Copy"].firstMatch
        guard copy.waitForExistence(timeout: 5) else { return fail("no Copy in the file's menu", app: files) }
        copy.tap()
        print("CROSSAPP pasteboard after Files Copy: \(UIPasteboard.general.types(forItemSet: nil) ?? [])")

        app.activate()
        app.row("docs").tap()
        XCTAssertTrue(app.row("docs/notes.txt").waitForExistence(timeout: 5))
        app.toolbars.buttons["Add"].tap()
        let paste = app.buttons.matching(NSPredicate(format: "label IN %@", ["Paste", "(Paste)"])).firstMatch
        guard paste.waitForExistence(timeout: 5) else { return fail("no Paste in ＋'s menu", app: app) }
        XCTAssertTrue(paste.isEnabled, "Paste is enabled for the copied file")
        paste.tap()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        XCTAssertFalse(springboard.buttons["Allow Paste"].waitForExistence(timeout: 3), "the system asked to paste")

        let pasted = app.row("docs/Pasted Text.txt").waitForExistence(timeout: 20)
        let rows = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "docs/")).allElementsBoundByIndex.map(\.identifier)
        print("CROSSAPP rows after ＋ > Paste: \(rows)")
        if !pasted { fail("the file from Files did not paste as Pasted Text.txt: \(rows)", app: app) }
        XCTAssertFalse(app.alerts.firstMatch.exists, app.alerts.firstMatch.label)
        files.activate()
        deleteItems(Self.helloPattern, in: files)
    }

    // MARK: - Helpers

    /// Copies the first photo in Photos (its long-press menu's Copy); false, failed, when there is none.
    private func copyFirstPhoto() -> Bool {
        let photos = XCUIApplication(bundleIdentifier: "com.apple.mobileslideshow")
        photos.launch()
        dismissWelcome(in: photos)
        let photo = firstPhoto(in: photos)
        guard photo.waitForExistence(timeout: 15) else {
            fail("no photo in Photos", app: photos)
            return false
        }
        photo.press(forDuration: 1.5)
        let copy = photos.buttons["Copy"].firstMatch
        guard copy.waitForExistence(timeout: 5) else {
            fail("no Copy in the photo's menu", app: photos)
            return false
        }
        copy.tap()
        return true
    }

    /// The first photo in Photos' library grid that takes a touch: the grid also lists cells off screen.
    private func firstPhoto(in photos: XCUIApplication) -> XCUIElement {
        let labelled = photos.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "Photo,"))
        let query = labelled.firstMatch.waitForExistence(timeout: 10) ? labelled : photos.images
        let deadline = Date().addingTimeInterval(10)
        repeat {
            if let cell = query.allElementsBoundByIndex.first(where: \.isHittable) { return cell }
            _ = query.firstMatch.waitForExistence(timeout: 1)
        } while Date() < deadline
        print("CROSSAPP no hittable photo:\n\(photos.debugDescription)")
        return query.firstMatch
    }

    /// Taps through a first-launch splash ("Continue"), when there is one.
    private func dismissWelcome(in app: XCUIApplication) {
        for label in ["Continue", "Not Now"] {
            let button = app.buttons[label]
            if button.waitForExistence(timeout: 3) { button.tap() }
        }
    }

    /// Paste from the long press below the rows; the system asks nothing (no "Allow Paste").
    private func pasteFromEmptySpace(in app: XCUIApplication) {
        app.collectionViews.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
            .press(forDuration: 1.2)
        let paste = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label IN %@", ["Paste", "(Paste)"])).firstMatch
        XCTAssertTrue(paste.waitForExistence(timeout: 5), "the empty-space menu offers Paste")
        XCTAssertTrue(paste.isEnabled, "Paste is enabled for the copied photo")
        paste.tap()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        XCTAssertFalse(springboard.buttons["Allow Paste"].waitForExistence(timeout: 3), "the system asked to paste")
        XCTAssertFalse(app.buttons["Allow Paste"].exists, "the system asked to paste")
    }

    /// Answers "… would like to paste from …" with `answer` (Allow Paste, Don't Allow), wherever the system
    /// shows it; the simulator shows none.
    private func answerPastePrompt(_ answer: String = "Allow Paste", in app: XCUIApplication? = nil) {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let candidates = [springboard.buttons[answer], app?.buttons[answer]].compactMap { $0 }
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if let button = candidates.first(where: \.exists) {
                button.tap()
                return
            }
            _ = springboard.buttons[answer].waitForExistence(timeout: 0.5)
        }
    }

    /// Files' labels for the "docs" folders and "hello.txt" files the tests paste ("docs 2", "hello 2.txt"; Files
    /// may leave the extension out).
    private static let docsPattern = #"docs( \d+)?(,.*)?"#
    private static let helloPattern = #"hello( \d+)?(\.txt)?(,.*)?"#

    /// Opens Files at On My iPhone / iPad; nil, failed, when it isn't there.
    private func openOnMyDevice() -> XCUIApplication? {
        let files = XCUIApplication(bundleIdentifier: "com.apple.DocumentsApp")
        files.launch()
        dismissWelcome(in: files)
        let tab = files.tabBars.buttons["Browse"].firstMatch
        let browse = tab.exists ? tab : files.buttons["Browse"].firstMatch
        if browse.waitForExistence(timeout: 5) { browse.tap() }
        let onMyDevice = files.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@", "On My")).firstMatch
        guard onMyDevice.waitForExistence(timeout: 10) else {
            fail("no On My iPhone in Files", app: files)
            return nil
        }
        onMyDevice.tap()
        // On iPhone, Browse's list goes once the folder is on screen; its rows aren't the folder's items.
        _ = files.cells.matching(NSPredicate(format: "label BEGINSWITH %@", "On My")).firstMatch
            .waitForNonExistence(timeout: 10)
        return files
    }

    /// Paste from a long press on Files' empty space; false, failed, when its menu has no Paste.
    private func pasteInFiles(_ files: XCUIApplication) -> Bool {
        files.collectionViews.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
            .press(forDuration: 1.5)
        // iOS 27's Files labels its menu's system paste item "(Paste)".
        let paste = files.descendants(matching: .any)
            .matching(NSPredicate(format: "label IN %@", ["Paste", "(Paste)"])).firstMatch
        guard paste.waitForExistence(timeout: 5) else {
            fail("no Paste in Files' menu", app: files)
            return false
        }
        paste.tap()
        answerPastePrompt()
        return true
    }

    /// Deletes the items `pattern` matches that a test pasted (and any left from earlier runs), best effort, so
    /// the next run starts with none.
    private func deleteItems(_ pattern: String, in files: XCUIApplication) {
        for _ in 0..<5 {
            let item = files.cells.matching(NSPredicate(format: "label MATCHES %@", pattern)).firstMatch
            guard item.exists, item.isHittable else { return }
            item.press(forDuration: 1.5)
            let delete = files.buttons["Delete"].firstMatch
            guard delete.waitForExistence(timeout: 3) else {
                return print("CROSSAPP no Delete for \(item.label):\n\(files.debugDescription)")
            }
            delete.tap()
            _ = item.waitForNonExistence(timeout: 5)
        }
    }

    /// The items Files lists whose label `pattern` matches.
    private func items(_ pattern: String, in files: XCUIApplication) -> XCUIElementQuery {
        files.descendants(matching: .any).matching(NSPredicate(format: "label MATCHES %@", pattern))
    }

    /// Fails with `message`, attaching what `app` shows.
    private func fail(_ message: String, app: XCUIApplication) {
        let tree = app.debugDescription
        print("CROSSAPP \(message):\n\(tree)")
        add(XCTAttachment(string: tree))
        add(XCTAttachment(screenshot: app.screenshot()))
        XCTFail(message)
    }
}
