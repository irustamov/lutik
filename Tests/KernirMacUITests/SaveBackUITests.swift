import AppKit
import XCTest

/// #3 save back: an entry opened in another app through the row menu's Open With comes back as an
/// Update when that app saves its copy (`OpenedFileWatcher`), and ⌘S writes it into the archive.
/// The copies live in Lutik's per-user cache folder (`/var/folders/…/C/<bundle id>/Kernir-OpenWith`, outside its
/// sandbox container: `OpenedFiles.defaultParent`), so these tests are also the spike for sandboxed editors:
/// TextEdit and Preview safe-save (write a temporary file, then replace the original) into another app's folder.
/// The runner never reads Lutik's folders or container (macOS asks the user for "data from other apps" and the
/// run hangs on the prompt); it only checks the archive in its own temp dir.
///
/// Other apps: TextEdit and Preview are driven with `XCUIApplication(bundleIdentifier:)`. A test skips when
/// the app it drives, or any Lutik, is already running, so it never quits an instance it didn't start. Tear
/// down closes only the entry's window, the one whose title is exactly the entry's file name (so the editor
/// doesn't reopen Lutik's copy at its next launch), and quits only the PID Open With launched.
final class SaveBackUITests: KernirMacUITestCase {
    private static let textEditID = "com.apple.TextEdit"
    private static let previewID = "com.apple.Preview"

    /// The editor this test drives, its bundle ID, and the PID Open With launched (none ran in set up).
    private var editor: XCUIApplication?
    private var editorID: String?
    private var editorPID: pid_t?
    /// The file name of the entry opened with the editor ("hello.txt"): the exact base title of the test's
    /// window. Tear down touches no other window.
    private var editorEntry: String?

    override func setUp() async throws {
        try await super.setUp()
        // Never take over or quit a Lutik someone else runs. This build's own Lutik (the previous test's, which
        // runningApplications may still list for a moment after it quit) is the base class's business.
        let own = Set(Self.ownInstances().map(\.processIdentifier))
        let others = ["com.kernir.app", "com.kernir.app.dev"]
            .flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0) }
            .filter { !own.contains($0.processIdentifier) && Self.isAlive($0.processIdentifier) }
        if let other = others.first {
            throw XCTSkip("A Lutik (\(other.bundleIdentifier ?? "?"), PID \(other.processIdentifier)) is already running; "
                          + "quit it before running SaveBackUITests.")
        }
    }

    override func tearDown() async throws {
        // Clean up after a failure too, and always reach super's tear down (it quits Lutik).
        continueAfterFailure = true
        if let editor, let pid = editorPID, let running = NSRunningApplication(processIdentifier: pid),
           !running.isTerminated {
            closeTestWindows(of: editor)
            // The editor's own ⌘Q, as a user quits (typeKey goes to that app, as its ⌘S did):
            // NSRunningApplication's terminate() left TextEdit running with no windows. A sheet or alert the quit
            // shows is never answered. The quit is checked on the PID, like the base class does.
            editor.activate()
            editor.typeKey("q", modifierFlags: .command)
            let quit = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !Self.isAlive(pid) }, object: nil)
            if await XCTWaiter().fulfillment(of: [quit], timeout: 10) != .completed {
                // Forced only when, right now, the editor has no window but the test's: a force quit could lose
                // the state of any other window (a user's document it restored, even after the entry's opened).
                let live = editor.windows.allElementsBoundByIndex.filter(\.exists).map(\.title)
                if live.allSatisfy(isTestWindowTitle) {
                    XCTFail("the editor (PID \(pid)) did not quit; forcing it. \(windowSummary(of: editor))")
                    running.forceTerminate()
                } else {
                    XCTFail("the editor (PID \(pid)) did not quit; left running, it has windows the test didn't "
                            + "open: \(live). \(windowSummary(of: editor))")
                }
            }
        }
        try await super.tearDown()
    }

    /// The spec's harness: hello.txt opens in TextEdit through Open With; text typed there and ⌘S come back
    /// as one Update (the window says Edited, Edit > Undo reads "Undo Update “hello.txt”"); ⌘S in Lutik
    /// writes the archive, which then holds the edited text.
    func testTextEditSaveComesBackAsUpdate() throws {
        try useEditor(Self.textEditID, named: "TextEdit")
        let archive = try openFixture("zip/deflate.zip")
        waitForArchive(app.row("hello.txt"))
        let before = try Self.sha256(of: archive)

        openWith("hello.txt", appName: "TextEdit")
        recordEditorPID(document: "hello")
        let textEdit = try XCTUnwrap(editor)
        let window = textEdit.windows.matching(NSPredicate(format: "title BEGINSWITH %@", "hello")).firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 30), "TextEdit opened no hello.txt window\n\(textEdit.debugDescription)")
        let text = window.textViews.firstMatch
        XCTAssertTrue(text.waitForExistence(timeout: 10), "no text view\n\(textEdit.debugDescription)")
        XCTAssertEqual(text.value as? String, "Hello, Kernir!\n", "not the entry's text")
        text.click()
        textEdit.typeKey(.downArrow, modifierFlags: .command)
        text.typeText(Self.addedText)
        textEdit.typeKey("s", modifierFlags: .command)
        waitForEditorSave(textEdit, window: window, shot: "textedit-saved")

        waitForUpdate(of: "hello.txt")

        // ⌘S in Lutik writes the archive; it then holds the text TextEdit saved.
        app.typeKey("s", modifierFlags: .command)
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline, try Self.sha256(of: archive) == before {
            XCTAssertNotEqual(app.state, .notRunning, "Lutik crashed while saving")
            if app.text(containing: "could not be saved").waitForExistence(timeout: 0.5) {
                XCTFail("Lutik's ⌘S failed: the archive could not be saved\n\(app.debugDescription)")
                return
            }
        }
        XCTAssertNotEqual(try Self.sha256(of: archive), before, "⌘S did not write the archive\n\(app.debugDescription)")
        XCTAssertTrue(editedWindow.waitForNonExistence(timeout: 10), "still Edited after ⌘S\n\(app.debugDescription)")
        let saved = try Self.unzip(archive, entry: "hello.txt")
        XCTAssertTrue(saved.hasPrefix("Hello, Kernir!\n") && saved.contains(Self.addedText),
                      "the archive's hello.txt is \(saved.debugDescription)")

        // Reopened from disk (open(_:) quits Lutik first): hello.txt is still there, with the rest.
        open(archive)
        waitForArchive(app.row("hello.txt"))
        XCTAssertEqual(app.visibleRowNames, ["docs", "empty-dir", "empty.txt", "hello.txt"])
    }

    /// Preview, the other sandboxed safe-saver: a PNG rotated (⌘R) and saved (⌘S) in Preview comes back as
    /// "Update “dot.png”".
    ///
    /// Preview detaches a copy inside the opening app's sandbox container (⌘S shows Save As), so the copies live
    /// outside it, in the per-user cache folder, where Preview saves in place (#3).
    func testPreviewRotateSaveComesBackAsUpdate() throws {
        try useEditor(Self.previewID, named: "Preview")
        let archive = workDirectory.appendingPathComponent("picture.zip")
        try Self.writePNGArchive(to: archive, from: workDirectory)
        open(archive)
        waitForArchive(app.row("dot.png"))

        openWith("dot.png", appName: "Preview")
        recordEditorPID(document: "dot")
        let preview = try XCTUnwrap(editor)
        let window = preview.windows.matching(NSPredicate(format: "title BEGINSWITH %@", "dot")).firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 30), "Preview opened no dot.png window\n\(preview.debugDescription)")
        window.click()
        preview.typeKey("r", modifierFlags: .command)
        preview.typeKey("s", modifierFlags: .command)
        waitForEditorSave(preview, window: window, shot: "preview-saved")

        waitForUpdate(of: "dot.png")
    }

    // MARK: - Helpers

    private static let addedText = "edited 4711"

    /// Skips when the app `id` already runs (never quit someone else's instance); else remembers it as ours.
    private func useEditor(_ id: String, named name: String) throws {
        guard NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty else {
            throw XCTSkip("\(name) is already running; this test never quits an instance it didn't start.")
        }
        editorID = id
        editor = XCUIApplication(bundleIdentifier: id)
    }

    /// Records the PID of the editor Open With just launched, then, once its window for `document` (the title's
    /// start) appears, logs the editor's windows: it may restore the user's last session, even autosaved
    /// Untitled documents (Open With doesn't pass -ApplePersistenceIgnoreState). Only a diagnostic: which windows
    /// are the test's is decided by exact title (`isTestWindowTitle`). Tear down quits only that PID.
    private func recordEditorPID(document: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let id = editorID else { return }
        let launched = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty
        }, object: nil)
        _ = XCTWaiter().wait(for: [launched], timeout: 30)
        editorPID = NSRunningApplication.runningApplications(withBundleIdentifier: id).first?.processIdentifier
        XCTAssertNotNil(editorPID, "Open With launched no \(id)", file: file, line: line)
        if let editorPID { report("editor \(id) PID \(editorPID)") }
        guard let editor else { return }
        let entryWindow = editor.windows.matching(NSPredicate(format: "title BEGINSWITH %@", document)).firstMatch
        guard entryWindow.waitForExistence(timeout: 30) else { return }
        report("editor windows when the entry's appeared: "
               + "\(editor.windows.allElementsBoundByIndex.filter(\.exists).map(\.title))")
    }

    /// Whether `title` is the test's window: its base title (without " — Edited") is exactly the entry's file
    /// name. Nothing else is the test's, not even "hello notes.rtf" for hello.txt or an Untitled window that
    /// appeared after the entry's.
    private func isTestWindowTitle(_ title: String) -> Bool {
        guard let entry = editorEntry else { return false }
        return Self.baseTitle(title) == entry
    }

    /// The editor's windows that are the test's (`isTestWindowTitle`).
    private func testWindows(of editor: XCUIApplication) -> [XCUIElement] {
        editor.windows.allElementsBoundByIndex.filter { $0.exists && isTestWindowTitle($0.title) }
    }

    /// A window title without TextEdit's " — Edited" (or " - Edited"), which comes and goes.
    private static func baseTitle(_ title: String) -> String {
        for suffix in [" — Edited", " - Edited"] where title.hasSuffix(suffix) {
            return String(title.dropLast(suffix.count))
        }
        return title
    }

    /// Closes the test's windows (`testWindows`, exact title) each with its own close button, so the close goes
    /// to that window even when Lutik is frontmost, and checks none is left. No other window or sheet is ever
    /// touched. A close sheet attached to a test window is answered without saving (Don’t Save, Revert Changes,
    /// or Delete when Lutik deleted its file on closing the archive): the test is over, and a save now would
    /// land one more Update in Lutik.
    private func closeTestWindows(of editor: XCUIApplication) {
        guard editorEntry != nil else { return }
        editor.activate()
        report("editor at tear down: \(windowSummary(of: editor))")
        let discard = NSPredicate(format: "title IN %@ OR label IN %@", Self.discardButtons, Self.discardButtons)
        for _ in 0..<10 {
            guard let window = testWindows(of: editor).first else { break }
            let sheet = window.sheets.firstMatch
            if sheet.exists {
                report("editor close sheet on \(window.title.debugDescription): \(Self.texts(of: sheet))")
                let button = sheet.buttons.matching(discard).firstMatch
                guard button.exists else { break }
                button.click()
                _ = sheet.waitForNonExistence(timeout: 2)
                continue
            }
            let close = window.buttons[XCUIIdentifierCloseWindow]
            guard close.exists else { break }
            close.click()
            _ = window.waitForNonExistence(timeout: 2)
        }
        XCTAssertTrue(testWindows(of: editor).isEmpty, "the editor still has the test's windows: "
                      + "\(windowSummary(of: editor))\n\(editor.debugDescription)")
    }

    /// The editor's windows, sheets and dialogs on one line, for the log.
    private func windowSummary(of editor: XCUIApplication) -> String {
        let windows = editor.windows.allElementsBoundByIndex.map { "\($0.title.debugDescription) [\($0.identifier)]" }
        let sheets = editor.sheets.allElementsBoundByIndex.map(Self.texts(of:))
        let dialogs = editor.dialogs.allElementsBoundByIndex.map(Self.texts(of:))
        return "windows \(windows), sheets \(sheets), dialogs \(dialogs)"
    }

    private static func texts(of element: XCUIElement) -> [String] {
        element.staticTexts.allElementsBoundByIndex.map { ($0.value as? String) ?? $0.label }
    }

    private static let discardButtons = ["Don’t Save", "Don't Save", "Revert Changes", "Delete"]

    /// Row menu > Open With > `appName` (or "`appName` (default)") on the row `name`, which becomes the
    /// test's entry: the editor's window titled exactly `name` is the test's (`isTestWindowTitle`).
    private func openWith(_ name: String, appName: String, file: StaticString = #filePath, line: UInt = #line) {
        editorEntry = name
        let row = app.row(name)
        row.select()
        let label = row.cells.firstMatch.staticTexts.firstMatch
        (label.exists ? label : row).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).rightClick()
        let submenu = app.menuItems.matching(NSPredicate(format: "title == %@", "Open With")).firstMatch
        XCTAssertTrue(submenu.waitForExistence(timeout: 5), "no Open With in the row menu\n\(app.debugDescription)",
                      file: file, line: line)
        submenu.hover()
        let item = app.menuItems.matching(NSPredicate(format: "title == %@ OR title == %@",
                                                      appName, "\(appName) (default)")).firstMatch
        if !item.waitForExistence(timeout: 3) { submenu.click() }
        XCTAssertTrue(item.waitForExistence(timeout: 5), "no \(appName) under Open With\n\(app.debugDescription)",
                      file: file, line: line)
        item.click()
    }

    /// Waits for the editor's window to show no unsaved changes after ⌘S. Fails with what the editor shows
    /// (a sheet or alert: no permission, can't save) when it doesn't.
    private func waitForEditorSave(_ editor: XCUIApplication, window: XCUIElement, shot: String,
                                   file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(15)
        var problem: XCUIElement { editor.sheets.firstMatch.exists ? editor.sheets.firstMatch : editor.dialogs.firstMatch }
        while Date() < deadline, !problem.exists, window.exists, window.title.contains("Edited") {
            _ = problem.waitForExistence(timeout: 0.5)
        }
        keepScreenshot(shot)
        guard window.exists else {
            XCTFail("the editor's window is gone after ⌘S (did it quit or crash?)\n\(editor.debugDescription)",
                    file: file, line: line)
            return
        }
        if problem.exists {
            let texts = problem.staticTexts.allElementsBoundByIndex.map { ($0.value as? String) ?? $0.label }
            report("editor sheet after ⌘S: \(texts)")
            XCTFail("the editor did not save its copy: \(texts)\n\(editor.debugDescription)", file: file, line: line)
        }
        report("editor window after ⌘S: \(window.title)")
        // Checked before Lutik is activated: TextEdit autosaves on losing focus, so a ⌘S that never reached it
        // would otherwise still come back as an Update.
        XCTAssertFalse(window.title.contains("Edited"), "the editor's ⌘S did not save: the window is \(window.title)",
                       file: file, line: line)
    }

    /// Back in Lutik: the copy's change came back as one Update, so the window is Edited and Edit > Undo
    /// names it.
    private func waitForUpdate(of name: String, file: StaticString = #filePath, line: UInt = #line) {
        app.activate()
        let cameBack = editedWindow.waitForExistence(timeout: 20)
        keepScreenshot("lutik-after-editor-save")
        report("Lutik Edited after the editor's save: \(cameBack)")
        XCTAssertTrue(cameBack, "the editor's save did not come back: the window isn't Edited\n\(app.debugDescription)",
                      file: file, line: line)
        XCTAssertEqual(undoMenuTitle(), "Undo Update “\(name)”", file: file, line: line)
    }

    /// Lutik's window while it has unsaved changes (its title says Edited).
    private var editedWindow: XCUIElement {
        app.windows.matching(NSPredicate(format: "title CONTAINS %@", "Edited")).firstMatch
    }

    /// Edit's first item (Undo …), read with the menu open, then closed again.
    private func undoMenuTitle() -> String {
        let edit = app.menuBars.menuBarItems["Edit"]
        edit.click()
        let undo = edit.menus.menuItems.element(boundBy: 0)
        _ = undo.waitForExistence(timeout: 5)
        let title = undo.title
        report("Edit menu first item: \(title), enabled \(undo.isEnabled)")
        app.typeKey(.escape, modifierFlags: [])
        return title
    }

    private func report(_ text: String) {
        XCTContext.runActivity(named: text) { _ in }
        print("SAVEBACK \(text)")
        fflush(stdout)
    }

    private func keepScreenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// `entry`'s text in `archive`, read with `/usr/bin/unzip -p`.
    private static func unzip(_ archive: URL, entry: String) throws -> String {
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        unzip.arguments = ["-p", archive.path, entry]
        let pipe = Pipe()
        unzip.standardOutput = pipe
        try unzip.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        unzip.waitUntilExit()
        guard unzip.terminationStatus == 0 else {
            throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: archive.path])
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// A ZIP with `dot.png` (8 × 4 pixels, so a rotation changes its bytes), made with `/usr/bin/zip`.
    private static func writePNGArchive(to archive: URL, from scratch: URL) throws {
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 4,
                                                 bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                 colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        for x in 0..<8 {
            for y in 0..<4 { rep.setColor(x < 4 ? .systemRed : .systemBlue, atX: x, y: y) }
        }
        let png = scratch.appendingPathComponent("dot.png")
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: png)
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.arguments = ["-q", "-j", archive.path, png.path]
        try zip.run()
        zip.waitUntilExit()
        guard zip.terminationStatus == 0 else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: archive.path])
        }
    }
}
