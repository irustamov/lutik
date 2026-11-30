import AppKit
import XCTest

/// "Test before replacing the original" and Quit: NSDocument's save activity spans the "Test … before
/// replacing it?" alert and the "Testing …" sheet of the test, so ⌘Q while either is up must not hang the
/// app. AppKit doesn't quit over a document's sheet (seen on macOS 26.7): the ⌘Q is dropped, the app
/// stays responsive and the save goes on; a later ⌘Q quits, or reviews the unsaved changes.
final class TestBeforeReplaceUITests: KernirMacUITestCase {
    /// Always Test: ⌘Q while the original is tested. The test and the save go on; once saved, ⌘Q quits.
    func testQuitWhileTheOriginalIsTested() throws {
        let archive = try writeSlowToTestArchive()
        setPolicy("alwaysTest")
        let guardian = try DiskGuard(watching: workDirectory)
        defer { guardian.stop() }
        open(archive)
        removeHelloAndSave()
        let testing = app.text(containing: "Testing “")
        XCTAssertTrue(testing.waitForExistence(timeout: 30), "no Testing sheet after ⌘S")
        app.typeKey("q", modifierFlags: .command)
        let duringTest = waitForQuitOrReview(timeout: 5)
        note("Always Test, ⌘Q during the test: \(duringTest)")
        // Quitting during the test would drop the save under way.
        XCTAssertNotEqual(duringTest, .quit, "⌘Q during the test quit the app")
        if duringTest == .stillWaiting {
            // The ⌘Q went no further: the test ends and the save writes the archive.
            let edited = app.windows.matching(NSPredicate(format: "title CONTAINS %@", "Edited")).firstMatch
            XCTAssertTrue(edited.waitForNonExistence(timeout: 240), "the save never finished after ⌘Q")
            XCTAssertFalse(testing.exists, "the Testing sheet is still up")
            app.typeKey("q", modifierFlags: .command)
            let afterSave = waitForQuitOrReview(timeout: 30)
            note("Always Test, ⌘Q after the save: \(afterSave)")
            XCTAssertEqual(afterSave, .quit, "⌘Q after the save didn't quit")
        }
        XCTAssertFalse(guardian.tripped, "free space fell; the app was stopped")
    }

    /// Ask: ⌘Q while the question is up. The question still answers; Cancel cancels the save, and the next ⌘Q
    /// reviews the unsaved changes.
    func testQuitWhileAskingToTest() throws {
        let archive = try writeSlowToTestArchive()
        setPolicy("ask")
        let guardian = try DiskGuard(watching: workDirectory)
        defer { guardian.stop() }
        open(archive)
        removeHelloAndSave()
        let question = app.text(containing: "before replacing it?")
        XCTAssertTrue(question.waitForExistence(timeout: 30), "no question after ⌘S")
        app.typeKey("q", modifierFlags: .command)
        let whileAsking = waitForQuitOrReview(timeout: 5)
        note("Ask, ⌘Q during the question: \(whileAsking)")
        XCTAssertNotEqual(whileAsking, .quit, "⌘Q during the question quit the app")
        if whileAsking == .stillWaiting {
            // Responsive: the question still answers.
            XCTAssertTrue(question.exists, "the question went away without an answer")
            let cancel = app.buttons["Cancel"].firstMatch
            XCTAssertTrue(cancel.waitForExistence(timeout: 10))
            cancel.click()
            let afterCancel = waitForQuitOrReview(timeout: 60)
            note("Ask, Cancel after ⌘Q: \(afterCancel)")
            if afterCancel == .stillWaiting {
                // The quit ended with the cancelled save: the window is still there and responds.
                XCTAssertTrue(app.row("zeros1.bin").waitForExistence(timeout: 10), "the window doesn't respond")
                app.typeKey("q", modifierFlags: .command)
                let afterQuit = waitForQuitOrReview(timeout: 30)
                note("Ask, ⌘Q after Cancel: \(afterQuit)")
                XCTAssertEqual(afterQuit, .review, "⌘Q after the cancelled save didn't review the changes")
            }
        }
        XCTAssertFalse(guardian.tripped, "free space fell; the app was stopped")
    }

    /// Always Test on a damaged original (corrupt/bad-crc.zip): the save is refused and the original kept; the
    /// result sheet says so and offers no Extract Undamaged Items….
    func testDamagedOriginalIsKept() throws {
        let archive = try copyFixture("corrupt/bad-crc.zip")
        let before = try Self.sha256(of: archive)
        setPolicy("alwaysTest")
        open(archive)
        removeHelloAndSave()
        let notSaved = app.text(containing: "Not saved: the original was kept.")
        XCTAssertTrue(notSaved.waitForExistence(timeout: 30), "no “Not saved” on the result sheet")
        XCTAssertFalse(app.buttons["Extract Undamaged Items…"].exists, "Extract Undamaged after a refused save")
        XCTAssertEqual(try Self.sha256(of: archive), before, "the refused save changed the original")
    }

    // MARK: - Helpers

    enum Outcome: String {
        case quit, review, stillWaiting
    }

    /// The app quits, or shows AppKit's "Do you want to save…" review, within `timeout`. A hung app fails the
    /// queries themselves (XCUITest can't snapshot it).
    private func waitForQuitOrReview(timeout: TimeInterval) -> Outcome {
        let review = app.text(containing: "Do you want to save")
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if app.state == .notRunning { return .quit }
            if review.exists { return .review }
            _ = review.waitForExistence(timeout: 0.5)
        } while Date() < deadline
        if app.state == .notRunning { return .quit }
        noteState()
        return .stillWaiting
    }

    /// What the app shows: its windows, sheets and texts.
    private func noteState() {
        let windows = app.windows.allElementsBoundByIndex.map(\.title)
        let sheets = app.sheets.count
        let texts = app.staticTexts.allElementsBoundByIndex.prefix(25).compactMap { text -> String? in
            let value = (text.value as? String) ?? text.label
            return value.isEmpty ? nil : String(value.prefix(80))
        }
        note("state: windows \(windows), sheets \(sheets), texts \(texts)")
    }

    private func note(_ line: String) {
        print("TestBeforeReplaceUITests outcome: \(line)")
        XCTContext.runActivity(named: line) { _ in }
    }

    private func setPolicy(_ policy: String) {
        if let index = app.launchArguments.firstIndex(of: "-KernirTestBeforeReplace") {
            app.launchArguments[index + 1] = policy
        } else {
            app.launchArguments += ["-KernirTestBeforeReplace", policy]
        }
    }

    /// Selects hello.txt, removes it with the toolbar's －, and presses ⌘S.
    private func removeHelloAndSave(file: StaticString = #filePath, line: UInt = #line) {
        let hello = app.row("hello.txt")
        waitForArchive(hello, timeout: 30, file: file, line: line)
        hello.select()
        XCTAssertTrue(app.deleteButton.isEnabled, file: file, line: line)
        app.deleteButton.click()
        XCTAssertTrue(hello.waitForNonExistence(timeout: 5), file: file, line: line)
        app.typeKey("s", modifierFlags: .command)
    }

    /// A deflated ZIP of three 2 GB files of zeros (sparse on disk, about 9 MB each zipped) and hello.txt: its
    /// test reads 6 GB, long enough to press ⌘Q under the Testing sheet. Made with `/usr/bin/zip`, bounded.
    private func writeSlowToTestArchive() throws -> URL {
        let scratch = workDirectory.appendingPathComponent("source", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        var paths: [String] = []
        for index in 1...3 {
            let url = scratch.appendingPathComponent("zeros\(index).bin")
            XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: nil))
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: 2 << 30)
            try handle.close()
            paths.append(url.path)
        }
        let hello = scratch.appendingPathComponent("hello.txt")
        try Data("Hello.\n".utf8).write(to: hello)
        paths.append(hello.path)
        let archive = workDirectory.appendingPathComponent("slow-to-test.zip")
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.arguments = ["-q", "-1", "-j", archive.path] + paths
        try zip.run()
        let deadline = Date().addingTimeInterval(180)
        while zip.isRunning, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        if zip.isRunning {
            zip.terminate()
            XCTFail("zip took over 3 minutes")
        }
        zip.waitUntilExit()
        guard zip.terminationStatus == 0 else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: archive.path])
        }
        return archive
    }
}

/// Stops this build's Lutik (by PID) if free space on the volume falls by more than 10 GB while a test runs:
/// a 6 GB archive of zeros must never be written out.
private final class DiskGuard: @unchecked Sendable {
    private let timer: DispatchSourceTimer
    private let lock = NSLock()
    private var isTripped = false

    var tripped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isTripped
    }

    init(watching url: URL) throws {
        let start = try Self.freeSpace(at: url)
        let limit = start - 10_000_000_000
        // As `KernirMacUITestCase.ownInstances()`, off the main actor.
        let runner = Bundle.main.bundleURL.standardizedFileURL
        let products = runner.deletingLastPathComponent()
        timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now(), repeating: .milliseconds(500))
        timer.setEventHandler { [weak self] in
            guard let self, let free = try? Self.freeSpace(at: url), free < limit else { return }
            self.lock.lock()
            self.isTripped = true
            self.lock.unlock()
            for pid in Self.ownPIDs(products: products, runner: runner) {
                kill(pid, SIGKILL)
            }
        }
        timer.resume()
    }

    func stop() {
        timer.cancel()
    }

    private static func ownPIDs(products: URL, runner: URL) -> [pid_t] {
        NSWorkspace.shared.runningApplications.filter {
            guard let bundle = $0.bundleURL?.standardizedFileURL else { return false }
            return bundle.deletingLastPathComponent() == products && bundle != runner
                && bundle.pathExtension == "app" && !bundle.lastPathComponent.hasSuffix("-Runner.app")
        }.map(\.processIdentifier)
    }

    private static func freeSpace(at url: URL) throws -> Int64 {
        let values = try url.resourceValues(forKeys: [.volumeAvailableCapacityKey])
        return Int64(values.volumeAvailableCapacity ?? 0)
    }
}
