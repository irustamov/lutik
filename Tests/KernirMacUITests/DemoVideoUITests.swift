import AppKit
import XCTest

/// Drives the demo video's Mac shots on the real app; LutikDemoRecorder films each one.
/// Not a regular test: it skips unless KERNIR_DEMO_VIDEO=1 (TEST_RUNNER_KERNIR_DEMO_VIDEO=1), and
/// only the demo video's Mac recording script (record-mac.sh, not in the public repository) runs it, after it installed Lutik to /Applications (ql-test.sh),
/// made Lutik the temporary default app for zip, and opened and placed one Finder window on a
/// scratch folder holding project.zip.
///
/// Shots: S2 Quick Look in Finder (Space on project.zip), S3a double-click opens the archive window
/// and two folders expand, S3b Space on cover.png opens the in-app preview and closes it, S3c
/// cover.png is dragged out into the Finder window.
///
/// Capture (window-only, never the desktop): one LutikDemoRecorder run per shot (a recorder tool,
/// path in KERNIR_DEMO_RECORDER, opened by record-mac.sh on this test's Darwin notifications so it holds
/// its own Screen Recording grant; see DemoScreenRecording). ScreenCaptureKit keeps only Lutik, Finder
/// and Quick Look windows, at 60 fps, cropped to KERNIR_DEMO_CROP. Each shot gives `<out>/<clip>.mp4`,
/// `<clip>-mid.jpg` and the recorder's `<clip>.mp4.done`; the editor sidecar
/// (the video project's ClipEvent: {t, x, y, action, key?} in clip pixels) is printed as
/// `DEMO-SIDECAR <clip> <json>` and record-mac.sh writes it to `<clip>.json`. There is no XCUIScreen
/// screenshot fallback: those shots show the whole display, including other apps.
/// `<out>` is KERNIR_DEMO_OUT, else a temporary folder. It must start empty: stale `.started`/`.done`
/// markers would confuse DemoScreenRecording.wait; record-mac.sh guarantees that by wiping $REC before each run.
@MainActor
final class DemoVideoUITests: XCTestCase {
    private var lutik: XCUIApplication!
    /// Set right after this test launched Lutik; tearDown terminates only then, never the owner's instance.
    private var launchedByTest = false
    private var outDirectory: URL!
    private var crop = CGRect.zero
    private var folderName = ""
    /// The slow, deliberate pause between actions, so the editor can trim.
    private let beat: TimeInterval = 0.8

    override func setUp() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["KERNIR_DEMO_VIDEO"] == "1" else {
            throw XCTSkip("Demo video driver: runs only from the demo video recording script record-mac.sh (TEST_RUNNER_KERNIR_DEMO_VIDEO=1).")
        }
        if let layout = KernirMacUITestCase.currentKeyboardLayoutID,
           !KernirMacUITestCase.supportedKeyboardLayoutIDs.contains(layout) {
            throw KernirMacUITestCase.UnsupportedKeyboardLayout(id: layout)
        }
        try skipIfLutikRunning()
        continueAfterFailure = false
        folderName = env["KERNIR_DEMO_FOLDER_NAME"] ?? "Lutik Demo"
        guard let path = env["KERNIR_DEMO_RECORDER"], FileManager.default.fileExists(atPath: path) else {
            throw DemoScreenRecording.Failure(message: "KERNIR_DEMO_RECORDER must name LutikDemoRecorder.app")
        }
        let parts = (env["KERNIR_DEMO_CROP"] ?? "").split(separator: ",").compactMap { Double($0) }
        if parts.count == 4 { crop = CGRect(x: parts[0], y: parts[1], width: parts[2], height: parts[3]) }
        outDirectory = env["KERNIR_DEMO_OUT"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("KernirDemoVideo", isDirectory: true)
        try FileManager.default.createDirectory(at: outDirectory, withIntermediateDirectories: true)
        print("DEMO-OUT \(outDirectory.path)")
    }

    /// launch() terminates a running instance of the app: never quit the owner's Lutik.
    private func skipIfLutikRunning() throws {
        if !NSRunningApplication.runningApplications(withBundleIdentifier: "com.kernir.app").isEmpty {
            throw XCTSkip("Lutik is already running (owner's instance); quit it yourself before recording.")
        }
    }

    override func tearDown() async throws {
        if launchedByTest, let lutik, lutik.state != .notRunning { lutik.terminate() }
    }

    // MARK: - The shots

    func testRecordDemo() throws {
        // Driving Finder: own PIDs only, never quit or kill other apps; one Mac UI run at a time.
        let finder = XCUIApplication(bundleIdentifier: "com.apple.finder")
        let window = finder.windows[folderName]
        XCTAssertTrue(window.waitForExistence(timeout: 10), "no Finder window \(folderName)\n\(finder.debugDescription)")
        if crop == .zero { crop = window.frame }
        dump(finder, "finder-start")

        // Lutik runs before the double-click, so the window opens with these launch arguments.
        try skipIfLutikRunning()
        lutik = XCUIApplication(bundleIdentifier: "com.kernir.app")
        lutik.launchArguments = ["-ApplePersistenceIgnoreState", "YES",
                                 "-KernirWindowFrame", "960x600",
                                 "-KernirPreviewFrameAutosave", "NO",
                                 "-KernirOpenWithDryRun", "YES"]
            + KernirMacUITestCase.welcomeSuppressionArguments
        lutik.launch()
        launchedByTest = true
        // No Lutik ran before launch (skipIfLutikRunning), so the newest instance is ours; record-mac.sh
        // kills only this pid at restore.
        if let ours = NSRunningApplication.runningApplications(withBundleIdentifier: "com.kernir.app")
            .max(by: { ($0.launchDate ?? .distantPast) < ($1.launchDate ?? .distantPast) }) {
            print("DEMO-LUTIK-PID \(ours.processIdentifier)")
        }
        finder.activate()
        XCTAssertTrue(window.waitForExistence(timeout: 5))
        let zip = finderItem("project.zip", in: window)
        XCTAssertTrue(zip.waitForExistence(timeout: 10), "no project.zip in Finder\n\(window.debugDescription)")
        hold(1.5)

        // S2: Quick Look in Finder.
        try shoot("S2") { rec in
            hold(beat)
            act(rec, "click", [zip.center]) { zip.center.click() }
            hold(beat)
            act(rec, "key:space", [zip.center]) { finder.typeKey(.space, modifierFlags: []) }
            hold(4.0)
        }
        dump(finder, "finder-ql")
        finder.typeKey(.space, modifierFlags: [])
        hold(1.5)

        // S3a: double-click opens the archive like a folder; expand two folders.
        try shoot("S3a") { rec in
            hold(beat)
            act(rec, "doubleClick", [zip.center]) { zip.center.doubleClick() }
            let readme = lutik.row("README.md")
            XCTAssertTrue(readme.waitForExistence(timeout: 15), "the archive window did not open\n\(lutik.debugDescription)")
            hold(1.2)
            for folder in ["assets", "src"] {
                let triangle = lutik.row(folder).disclosureTriangles.firstMatch
                act(rec, "click", [triangle.center]) { lutik.row(folder).expand() }
                hold(beat)
            }
            hold(1.0)
        }
        dump(lutik, "lutik-open")

        // S3b: Space on cover.png opens the in-app preview; Space closes it.
        try shoot("S3b") { rec in
            let row = lutik.row("cover.png")
            let name = row.cells.firstMatch.staticTexts.firstMatch.center
            hold(beat)
            act(rec, "click", [name]) { row.select() }
            hold(beat)
            act(rec, "key:space", [name]) { lutik.archiveOutline.typeKey(.space, modifierFlags: []) }
            let preview = lutik.children(matching: .any).matching(identifier: "preview").firstMatch
            XCTAssertTrue(preview.waitForExistence(timeout: 10), "no preview window\n\(lutik.debugDescription)")
            hold(3.0)
            act(rec, "key:space", [name]) { lutik.typeKey(.space, modifierFlags: []) }
            _ = preview.waitForNonExistence(timeout: 5)
            hold(1.0)
        }

        // S3c: drag cover.png out into the Finder window.
        try shoot("S3c") { rec in
            let from = lutik.row("cover.png").cells.firstMatch.staticTexts.firstMatch.center
            // The strip of the Finder window right of the centered 960-point archive window.
            let to = window.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: window.frame.width - 130, dy: window.frame.height * 0.42))
            hold(beat)
            act(rec, "drag", [from, to]) {
                from.press(forDuration: 0.6, thenDragTo: to, withVelocity: XCUIGestureVelocity(350),
                           thenHoldForDuration: 0.6)
            }
            let dropped = finderItem("cover.png", in: window)
            XCTAssertTrue(dropped.waitForExistence(timeout: 10), "cover.png did not land in Finder\n\(window.debugDescription)")
            hold(1.6)
        }
        dump(finder, "finder-end")
        lutik.terminate()
    }

    // MARK: - Helpers

    /// A Finder item in `window` (icon view shows it as an image or text field labelled with its name).
    private func finderItem(_ name: String, in window: XCUIElement) -> XCUIElement {
        window.descendants(matching: .any)
            .matching(NSPredicate(format: "(elementType == %lu OR elementType == %lu) AND (label == %@ OR value == %@)",
                                  XCUIElement.ElementType.image.rawValue,
                                  XCUIElement.ElementType.textField.rawValue, name, name))
            .firstMatch
    }

    /// Records one clip around `body`.
    private func shoot(_ clip: String, _ body: (DemoEventLog) throws -> Void) throws {
        let rec = DemoEventLog()
        let movie = DemoScreenRecording(movie: outDirectory.appendingPathComponent("\(clip).mp4"))
        try movie.start()
        rec.begin()
        do {
            try body(rec)
        } catch {
            _ = try? movie.stop()
            throw error
        }
        let done = try movie.stop()
        // The sandboxed runner cannot write the sidecar next to the movie: record-mac.sh takes it from the log.
        let sidecar = try rec.sidecar(recording: done)
        print("DEMO-SIDECAR \(clip) \(sidecar)")
        print("DEMO-CLIP \(clip) movie=\(movie.movie.path) frames=\(done["frames"] ?? "?") fps=\(done["fps"] ?? "?")"
              + " dropped=\(done["dropped"] ?? "?") apps=\(done["apps"] ?? "?")")
    }

    /// Waits `seconds` with the main run loop alive.
    private func hold(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    /// Runs one action and logs it with its screen points.
    private func act(_ rec: DemoEventLog, _ kind: String, _ points: [XCUICoordinate], _ body: () -> Void) {
        let screenPoints = points.map(\.screenPoint)
        let start = rec.now
        body()
        rec.mark(kind, points: screenPoints, start: start, end: rec.now)
    }

    private func dump(_ app: XCUIApplication, _ name: String) {
        try? app.debugDescription.write(to: outDirectory.appendingPathComponent("\(name).txt"), atomically: true,
                                        encoding: .utf8)
    }
}

private extension XCUIElement {
    var center: XCUICoordinate { coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)) }
}

/// The timed actions (clicks, keys, drags) of one clip, for the editor's sidecar. It takes no
/// screenshots. It is touched from the main actor only.
@MainActor
final class DemoEventLog {
    private var events: [[String: Any]] = []
    private var origin: CFTimeInterval = 0

    var now: Double { CACurrentMediaTime() - origin }

    func begin() { origin = CACurrentMediaTime() }

    func mark(_ kind: String, points: [CGPoint], start: Double, end: Double) {
        events.append(["kind": kind, "t0": start, "t1": end, "points": points.map { [Double($0.x), Double($0.y)] }])
    }

    /// The editor's sidecar for a LutikDemoRecorder movie, from its `.done` summary (first frame's
    /// host time, crop in points, pixel scale). Event times bracket the whole XCUITest call, so each
    /// action sits shortly after its start, and a drag ends before the 0.6 s hold that closes the gesture.
    func sidecar(recording done: [String: Any]) throws -> String {
        guard let firstFrame = done["firstFrameHostTime"] as? Double, let scale = done["scale"] as? Double,
              let crop = done["crop"] as? [Double], crop.count == 4
        else { throw DemoScreenRecording.Failure(message: "bad recorder summary \(done)") }
        let offset = origin - firstFrame
        func pixel(_ point: [Double]) -> [String: Double] {
            ["x": ((point[0] - crop[0]) * scale).rounded(), "y": ((point[1] - crop[1]) * scale).rounded()]
        }
        var sidecar: [[String: Any]] = []
        func add(_ t: Double, _ point: [Double], _ action: String, key: String? = nil) {
            var event: [String: Any] = ["t": t + offset, "action": action]
            pixel(point).forEach { event[$0.key] = $0.value }
            if let key { event["key"] = key }
            sidecar.append(event)
        }
        for event in events {
            guard let kind = event["kind"] as? String, let t0 = event["t0"] as? Double, let t1 = event["t1"] as? Double,
                  let points = event["points"] as? [[Double]], let start = points.first else { continue }
            switch kind {
            case "click": add(t0 + 0.15, start, "click")
            case "doubleClick": add(t0 + 0.15, start, "dblclick")
            case "drag":
                add(t0 + 0.15, start, "dragStart")
                if let end = points.last { add(max(t0 + 0.3, t1 - 0.6), end, "dragEnd") }
            default:
                if kind.hasPrefix("key:") { add(t0 + 0.1, start, "key", key: String(kind.dropFirst(4))) }
            }
        }
        let data = try JSONSerialization.data(withJSONObject: sidecar, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }
}

/// One LutikDemoRecorder run (the recorder tool). The test runner is app-sandboxed
/// (it reads anywhere but writes only inside its container), so it neither launches the recorder
/// nor writes markers: it posts the Darwin notifications `com.kernir.demo.<clip>.start` / `.stop`
/// (reposted each second until the marker shows, so none is lost) and record-mac.sh,
/// outside the sandbox, opens the recorder (new instance, not activated, crop and poster from the
/// script) and creates `<movie>.stop`. Start waits for `<movie>.started` (first frame written), stop
/// for `<movie>.done`; `<movie>.error` (e.g. "no-permission") fails either.
@MainActor
final class DemoScreenRecording {
    struct Failure: Error, CustomStringConvertible {
        let message: String
        var description: String { message }
    }

    let movie: URL

    init(movie: URL) {
        self.movie = movie
    }

    private func marker(_ suffix: String) -> URL { URL(fileURLWithPath: movie.path + suffix) }

    private var clip: String { movie.deletingPathExtension().lastPathComponent }

    /// Asks record-mac.sh to start the recorder and waits for its first frame.
    func start() throws {
        _ = try wait(for: ".started", timeout: 20, posting: "start")
    }

    /// Asks record-mac.sh to stop the recorder and returns its `.done` summary.
    @discardableResult
    func stop() throws -> [String: Any] {
        try wait(for: ".done", timeout: 30, posting: "stop")
    }

    private func post(_ request: String) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             CFNotificationName("com.kernir.demo.\(clip).\(request)" as CFString),
                                             nil, nil, true)
    }

    private func wait(for suffix: String, timeout: TimeInterval, posting request: String) throws -> [String: Any] {
        let end = Date().addingTimeInterval(timeout)
        var nextPost = Date.distantPast
        while Date() < end {
            if Date() >= nextPost {
                post(request)
                nextPost = Date().addingTimeInterval(1)
            }
            if let text = try? String(contentsOf: marker(".error"), encoding: .utf8) {
                throw Failure(message: "LutikDemoRecorder failed: \(text.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
            if let data = try? Data(contentsOf: marker(suffix)),
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                return object
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        throw Failure(message: "LutikDemoRecorder wrote no \(suffix) for \(movie.lastPathComponent) in \(Int(timeout)) s")
    }
}
