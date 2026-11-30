import UIKit
import XCTest

/// Swiping in the preview to the folder level's next and previous file (`PreviewQueue`), in an
/// archive opened from disk, in a new archive, and in that new archive once saved. Owner report
/// (iPhone, App Store build of 57fe8547): in a new archive with photos added, a tapped photo
/// previews but a swipe doesn't go to the next file. These tests are the repro.
@MainActor
final class PreviewSwipeUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    // MARK: - An archive opened from disk

    /// Four real images at the root; the second previewed, a swipe left shows the third, a swipe
    /// right the second again.
    func testSwipeBetweenImagesInExistingArchive() throws {
        let zip = try SwipeArchive.write(SwipeArchive.images(), prefix: "SwipeImages")
        let app = XCUIApplication()
        app.launchOpening(fileAt: zip)
        let row = app.row("b.png")
        app.waitForArchive(row)

        row.tap()
        app.assertSwipes(from: "b", next: "c")
    }

    /// The same with plain text files: whether images matter.
    func testSwipeBetweenTextFilesInExistingArchive() throws {
        let zip = try SwipeArchive.write(SwipeArchive.texts(), prefix: "SwipeTexts")
        let app = XCUIApplication()
        app.launchOpening(fileAt: zip)
        let row = app.row("b.txt")
        app.waitForArchive(row)

        row.tap()
        app.assertSwipes(from: "b", next: "c", marker: { "File \($0)," })
    }

    // MARK: - A new archive

    /// A new archive gets four images, copied in another archive: that archive's four files selected
    /// (⌘A) and copied (⌘C), then New Archive > Create, ＋ > Paste. (A folder copied in another archive
    /// pastes nothing in iOS, and the runner's own pasteboard images don't load in the app on iPhone;
    /// the Photos picker isn't drivable everywhere, `testSwipeBetweenPhotosInNewArchive` tries it.) A
    /// swipe goes to the next one; then Save, and the same swipe again.
    func testSwipeBetweenImagesInNewArchiveThenAfterSave() throws {
        try skipUnlessLaunchView()
        let source = try SwipeArchive.write(SwipeArchive.images(), prefix: "SwipeSource")
        let app = XCUIApplication()
        app.launchOpening(fileAt: source)
        app.waitForArchive(app.row("d.png"))
        app.copyAllRows(count: 4)
        // Select mode off (Done, in the bar's overflow menu as Select is), then back to the browser.
        let done = app.buttons["Done"].firstMatch
        if !done.exists { app.navigationBars.buttons["More"].firstMatch.tap() }
        XCTAssertTrue(done.waitForExistence(timeout: 5), app.debugDescription)
        done.tap()
        app.backButton.tap()
        XCTAssertTrue(app.waitForLaunchBrowserInFront(timeout: 10), app.debugDescription)

        app.tapNewArchive()
        let create = app.saveOptionsButton("Create")
        XCTAssertTrue(create.waitForExistence(timeout: 10), app.debugDescription)
        create.tap()
        XCTAssertTrue(app.staticTexts["No Items"].waitForExistence(timeout: 15), app.debugDescription)

        app.toolbars.buttons["Add"].tap()
        let paste = app.buttons["Paste"].firstMatch
        XCTAssertTrue(paste.waitForExistence(timeout: 5), app.debugDescription)
        paste.tap()
        XCTAssertTrue(app.staticTexts["No Items"].waitForNonExistence(timeout: 20),
                      "the paste added nothing\n\(app.debugDescription)")
        app.assertSaveOnBar()

        let names = app.listedRows()
        XCTAssertGreaterThanOrEqual(names.count, 3, "rows: \(names)\n\(app.debugDescription)")
        let second = names[1], third = names[2]
        let row = app.row(second)
        row.tap()
        app.assertSwipes(from: second.baseName, next: third.baseName, context: "new archive, before Save")
        app.closeSwipePreview()

        app.navigationBars.buttons["Save"].firstMatch.tap()
        let keep = app.alerts.firstMatch.buttons["Keep"].firstMatch
        if keep.waitForExistence(timeout: 2) { keep.tap() }
        XCTAssertTrue(app.navigationBars.buttons["Save"].firstMatch.waitForNonExistence(timeout: 30),
                      "the save did not finish\n\(app.debugDescription)")
        XCTAssertFalse(app.alerts.firstMatch.exists, app.alerts.firstMatch.debugDescription)

        XCTAssertTrue(row.waitForExistence(timeout: 10), app.debugDescription)
        row.tap()
        app.assertSwipes(from: second.baseName, next: third.baseName, context: "new archive, after Save")
    }

    /// The owner's own steps where the simulator allows: New Archive > Create > ＋ > Photos…, three
    /// photos, then a swipe from the second. Skipped when the Photos picker shows no photos to tap.
    func testSwipeBetweenPhotosInNewArchive() throws {
        try skipUnlessLaunchView()
        let app = XCUIApplication()
        app.launchSkippingWelcome()
        app.tapNewArchive()
        let create = app.saveOptionsButton("Create")
        XCTAssertTrue(create.waitForExistence(timeout: 10), app.debugDescription)
        create.tap()
        XCTAssertTrue(app.staticTexts["No Items"].waitForExistence(timeout: 15), app.debugDescription)

        app.toolbars.buttons["Add"].tap()
        let photos = app.buttons["Photos…"].firstMatch
        XCTAssertTrue(photos.waitForExistence(timeout: 5), app.debugDescription)
        photos.tap()
        // A photo cell's label is "Photo, <date>" (not the filter menu's "Photo and video camera").
        let anyImage = app.images.matching(NSPredicate(format: "label BEGINSWITH %@", "Photo, "))
        guard anyImage.firstMatch.waitForExistence(timeout: 15), anyImage.count >= 3 else {
            app.attachScreenshot("Photos picker")
            throw XCTSkip("The Photos picker shows fewer than three photos to tap\n\(app.debugDescription)")
        }
        for index in 0..<3 { anyImage.element(boundBy: index).tap() }
        let add = app.buttons.matching(NSPredicate(format: "label IN %@ OR identifier IN %@",
                                                   ["Add", "Done"], ["Add", "Done"])).firstMatch
        guard add.waitForExistence(timeout: 5) else {
            app.attachScreenshot("Photos picker, three picked")
            throw XCTSkip("No Add button on the Photos picker\n\(app.debugDescription)")
        }
        add.tap()
        guard app.staticTexts["No Items"].waitForNonExistence(timeout: 30) else {
            app.attachScreenshot("Photos picker, after Add")
            throw XCTSkip("The Photos picker added nothing (not drivable here)\n\(app.debugDescription)")
        }
        app.assertSaveOnBar()

        let rows = app.listedRows()
        XCTAssertGreaterThanOrEqual(rows.count, 3, "rows: \(rows)\n\(app.debugDescription)")
        let second = rows[1], third = rows[2]
        app.row(second).tap()
        app.assertSwipes(from: second.baseName, next: third.baseName, context: "photos in a new archive")
    }

}

extension XCUIApplication {
    /// The preview is up on `from`; a swipe left shows `next`, a swipe right `from` again.
    func assertSwipes(from: String, next: String, context: String = "", marker: ((String) -> String)? = nil,
                      file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(previewController.waitForExistence(timeout: 15), "the preview did not come up\n\(debugDescription)",
                      file: file, line: line)
        XCTAssertTrue(previewShowsContent(from, marker: marker?(from), timeout: 10),
                      "the preview does not show \(from)\n\(debugDescription)", file: file, line: line)
        // The preview's own presentation is over before the swipe. An image's preview on iPhone
        // comes up without its bars (no Done): then the image settles.
        let settle = previewDoneButton.waitForExistence(timeout: 3) ? previewDoneButton : shownPreviewImage
        waitUntilSettled(settle, waitForKeyboard: false, file: file, line: line)
        attachScreenshot("\(context) preview of \(from)")

        swipePreview(toward: next, left: true, context: context, marker: marker?(next), file: file, line: line)
        swipePreview(toward: from, left: false, context: context, marker: marker?(from), file: file, line: line)
    }

    /// One swipe (a flick, as a finger's) in the preview, expecting `title` after it. On failure a slow
    /// drag is tried too, for the report only: the failure says whether that one moved.
    private func swipePreview(toward title: String, left: Bool, context: String, marker: String?,
                              file: StaticString, line: UInt) {
        let direction = left ? "left" : "right"
        if left { previewController.swipeLeft() } else { previewController.swipeRight() }
        if previewShowsContent(title, marker: marker, timeout: 8) { return }
        attachScreenshot("\(context) after a swipe \(direction)")
        let afterSwipe = previewController.debugDescription
        let bars = previewController.navigationBars.allElementsBoundByIndex.map(\.identifier)
        let buttons = previewController.buttons.allElementsBoundByIndex
            .map { $0.identifier.isEmpty ? $0.label : $0.identifier }

        let start = previewController.coordinate(withNormalizedOffset: CGVector(dx: left ? 0.9 : 0.1, dy: 0.5))
        let end = previewController.coordinate(withNormalizedOffset: CGVector(dx: left ? 0.1 : 0.9, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0)
        let dragged = previewShowsContent(title, marker: marker, timeout: 8)
        attachScreenshot("\(context) after a slow drag \(direction)")
        XCTFail("[\(context)] A swipe \(direction) did not show \(title) (a slow drag after it "
                + "\(dragged ? "did" : "did not either")). Preview bars: \(bars), buttons: \(buttons)\n"
                + previewController.debugDescription + "\nRight after the swipe:\n" + afterSwipe, file: file, line: line)
    }
}

extension XCUIApplication {
    /// ⌘A then ⌘C in the open archive: Select mode with every row of the folder, copied (Copy's
    /// export on the pasteboard, its change count moved). Each key once more when the simulator
    /// dropped it (`pressKeyAfterLaunch`); fails when the keys don't arrive (the key case of the new
    /// archive's swipe, so never skipped).
    func copyAllRows(count: Int, file: StaticString = #filePath, line: UInt = #line) {
        let selected = cells.matching(NSPredicate(format: "isSelected == true"))
        pressKeyAfterLaunch("a", modifierFlags: .command)
        if !waitFor({ selected.count == count }, timeout: 3) { typeKey("a", modifierFlags: .command) }
        guard waitFor({ selected.count == count }, timeout: 5) else {
            XCTFail("⌘A never reached the app: it did not select the \(count) rows (\(selected.count) selected)\n"
                    + debugDescription, file: file, line: line)
            return
        }
        let before = UIPasteboard.general.changeCount
        typeKey("c", modifierFlags: .command)
        if !waitFor({ UIPasteboard.general.changeCount != before }, timeout: 5) {
            typeKey("c", modifierFlags: .command)
        }
        guard waitFor({ UIPasteboard.general.changeCount != before }, timeout: 10) else {
            XCTFail("⌘C never reached the app's Copy: the pasteboard is unchanged\n" + debugDescription,
                    file: file, line: line)
            return
        }
        XCTAssertTrue(staticTexts["Copying…"].waitForNonExistence(timeout: 10), debugDescription, file: file, line: line)
    }

    /// Polls `condition` every 0.25 s until it holds or `timeout` passes.
    func waitFor(_ condition: () -> Bool, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.25)
        } while Date() < deadline
        return condition()
    }
}

extension XCUIApplication {
    /// The list's rows, in order (identifier = archive path, here the name).
    func listedRows() -> [String] {
        collectionViews.firstMatch.buttons.allElementsBoundByIndex.map(\.identifier).filter { !$0.isEmpty }
    }

    /// Quick Look's own image views: the plain one, or Markup's when the archive takes edits (`.createCopy`).
    /// Only these count as an image page's content: a bar's icons or a blank page's placeholder don't.
    /// Both identifiers are Quick Look's private ones: re-check them after each iOS release. A rename
    /// fails the content checks (no image found), it never lets a blank page pass.
    static let previewImageIdentifiers = [
        "QLImageItemViewControllerImageViewAccessibilityIdentifier",
        "QLMarkupImageItemViewControllerMarkupImageViewAccessibilityIdentifier",
    ]

    /// Quick Look's image views (`previewImageIdentifiers`) in the preview.
    var previewImages: XCUIElementQuery {
        previewController.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier IN %@", Self.previewImageIdentifiers))
    }

    /// The preview's image page in view (an image's preview).
    var shownPreviewImage: XCUIElement { previewImages.firstMatch }

    /// The preview shows `title`'s content in view: an element labelled with `marker` (a text file's
    /// text), else one of Quick Look's image views (`previewImageIdentifiers`) labelled with the name,
    /// else (an editable image: Markup's image isn't labelled with the name) the bar titled `title` over
    /// one of those image views in view, not a blank page with the bar's title only. An image opens with
    /// its bars hidden: a tap shows them.
    func previewShowsContent(_ title: String, marker: String?, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        let query = marker.map { previewController.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", $0)) }
            ?? previewController.images.matching(NSPredicate(
                format: "(label == %@ OR label BEGINSWITH %@) AND identifier IN %@",
                title, title + ".", Self.previewImageIdentifiers))
        var tapped = Date.distantPast
        while true {
            // A pass that starts past the deadline is the last one, without a tap. A tap's own wait for
            // the app to idle can stall a minute (Quick Look's page still animating: "App animations
            // complete notification not received") and outlast `timeout`: the page it brought up is still
            // read once after it, not given up unseen.
            let lastPass = Date() >= deadline
            let bounds = previewController.frame
            if query.allElementsBoundByIndex.contains(where: { bounds.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }) {
                return true
            }
            // One snapshot a pass: Markup's page is a deep tree, element by element queries take seconds.
            if marker == nil {
                var titled = false, anyBar = false, image = false, imageID = ""
                func walk(_ node: XCUIElementSnapshot) {
                    if node.elementType == .navigationBar {
                        anyBar = true
                        titled = titled || node.identifier == title || node.identifier.hasPrefix(title + ".")
                    }
                    if Self.previewImageIdentifiers.contains(node.identifier),
                       bounds.contains(CGPoint(x: node.frame.midX, y: node.frame.midY)) {
                        image = true
                        imageID = node.identifier
                    }
                    node.children.forEach(walk)
                }
                if let shot = try? previewController.snapshot() { walk(shot) }
                // Once the archive is saved, Quick Look nests Markup's page some ten levels deeper, past
                // the snapshot's depth (14 nodes, no image): then the element queries, which reach it.
                if !image {
                    let shown = previewImages.allElementsBoundByIndex
                        .first { bounds.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }
                    image = shown != nil
                    imageID = shown?.identifier ?? ""
                    let bars = previewController.navigationBars.allElementsBoundByIndex.map(\.identifier)
                    anyBar = !bars.isEmpty
                    titled = bars.contains { $0 == title || $0.hasPrefix(title + ".") }
                }
                if titled, image {
                    print("previewShowsContent(\(title)): bar title over \(imageID)")
                    return true
                }
                // A tap while the preview still comes up can be lost: again after 2 s without bars.
                if !lastPass, !anyBar, image, Date().timeIntervalSince(tapped) > 2 {
                    previewController.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
                    tapped = Date()
                    continue
                }
            }
            if lastPass { return false }
            Thread.sleep(forTimeInterval: 0.25)
        }
    }

    /// Done on the preview; with its bars hidden (an image on iPhone), a tap shows them first.
    func closeSwipePreview(file: StaticString = #filePath, line: UInt = #line) {
        if !previewDoneButton.waitForExistence(timeout: 2) {
            previewController.tap()
            _ = previewDoneButton.waitForExistence(timeout: 5)
        }
        closePreview(file: file, line: line)
    }
}

private extension String {
    /// The name without its extension, as a preview's title may be.
    var baseName: String { (self as NSString).deletingPathExtension }
}

/// A small stored ZIP the runner writes, for files no fixture has (real images). The app's fixture
/// hook copies it into Documents (`launchOpening(fileAt:)`).
enum SwipeArchive {
    /// Four real images, a.jpg b.png c.jpg d.png, in `folder` if given.
    static func images(in folder: String? = nil) -> [(String, Data)] {
        let colors: [UIColor] = [.systemRed, .systemGreen, .systemBlue, .systemOrange]
        return ["a.jpg", "b.png", "c.jpg", "d.png"].enumerated().map { index, name in
            let image = UIGraphicsImageRenderer(size: CGSize(width: 96, height: 96)).image { context in
                colors[index].setFill()
                context.fill(CGRect(x: 0, y: 0, width: 96, height: 96))
                UIColor.white.setFill()
                context.fill(CGRect(x: 16 + 16 * index, y: 40, width: 16, height: 16))
            }
            let data = name.hasSuffix(".png") ? image.pngData()! : image.jpegData(compressionQuality: 0.9)!
            return (folder.map { "\($0)/\(name)" } ?? name, data)
        }
    }

    /// Four text files, a.txt to d.txt.
    static func texts() -> [(String, Data)] {
        ["a", "b", "c", "d"].map { ("\($0).txt", Data("File \($0), for the swipe test.\n".utf8)) }
    }

    /// Writes `entries` (folders implied by the paths) as a stored ZIP under a unique name.
    static func write(_ entries: [(String, Data)], prefix: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("SwipeArchives", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("\(prefix)-\(UUID().uuidString.prefix(8)).zip")
        var folders: [String] = []
        for (path, _) in entries {
            let parts = path.split(separator: "/").dropLast()
            for depth in parts.indices {
                let folder = parts[...depth].joined(separator: "/") + "/"
                if !folders.contains(folder) { folders.append(folder) }
            }
        }
        try zip(folders.map { ($0, Data()) } + entries).write(to: url)
        return url
    }

    /// A ZIP with every entry stored (method 0), dated 1980-01-01.
    static func zip(_ entries: [(String, Data)]) -> Data {
        var out = Data()
        var central = Data()
        for (path, data) in entries {
            let name = Data(path.utf8)
            let crc = crc32(data)
            let offset = UInt32(out.count)
            out.le32(0x0403_4b50); out.le16(20); out.le16(0x0800); out.le16(0); out.le16(0); out.le16(0x21)
            out.le32(crc); out.le32(UInt32(data.count)); out.le32(UInt32(data.count))
            out.le16(UInt16(name.count)); out.le16(0)
            out.append(name); out.append(data)

            central.le32(0x0201_4b50); central.le16(20); central.le16(20); central.le16(0x0800); central.le16(0)
            central.le16(0); central.le16(0x21)
            central.le32(crc); central.le32(UInt32(data.count)); central.le32(UInt32(data.count))
            central.le16(UInt16(name.count)); central.le16(0); central.le16(0); central.le16(0); central.le16(0)
            central.le32(path.hasSuffix("/") ? 0x10 : 0); central.le32(offset)
            central.append(name)
        }
        let centralOffset = UInt32(out.count)
        out.append(central)
        out.le32(0x0605_4b50); out.le16(0); out.le16(0)
        out.le16(UInt16(entries.count)); out.le16(UInt16(entries.count))
        out.le32(UInt32(central.count)); out.le32(centralOffset); out.le16(0)
        return out
    }

    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = crc & 1 == 1 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1 }
        }
        return ~crc
    }
}

private extension Data {
    mutating func le16(_ value: UInt16) { Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) } }
    mutating func le32(_ value: UInt32) { Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) } }
}
