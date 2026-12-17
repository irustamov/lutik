import XCTest

/// Drives the demo video's iPhone shot (S4) on a simulator that the demo video's iOS recording script
/// (record-ios.sh, not in the public repository) records: Files opens `project.zip` in Lutik (Open With), Lutik lists it, `cover.png` previews, and the
/// preview's share sheet saves it with Save to Files into On My iPhone.
///
/// Skips unless `KERNIR_DEMO_VIDEO=1` (`xcodebuild` passes `TEST_RUNNER_KERNIR_DEMO_VIDEO`
/// to the runner as `KERNIR_DEMO_VIDEO`), so a normal suite run spends no time here.
/// The script puts `project.zip` into On My iPhone first. `DEMO_SOURCE=browser` starts in Lutik's
/// own document browser instead of the Files app. Every action is logged with its wall-clock
/// time and screen point into `DEMO_OUT/S4-events.json`, with the element tree per step, so the
/// editor can line taps up with the recording (which starts before the run).
@MainActor
final class DemoVideoUITests: XCTestCase {
    private struct Event: Codable {
        let action: String
        let target: String
        let epoch: Double
        let x: Double?
        let y: Double?
    }

    private var events: [Event] = []
    private var outDir: URL?
    /// The pause between actions, so the clip reads at a deliberate pace.
    private let beat: TimeInterval = 0.8

    override func setUpWithError() throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["KERNIR_DEMO_VIDEO"] == "1", "demo video only: set TEST_RUNNER_KERNIR_DEMO_VIDEO=1")
        continueAfterFailure = false
        if let dir = env["DEMO_OUT"], !dir.isEmpty {
            outDir = URL(fileURLWithPath: dir, isDirectory: true)
            try FileManager.default.createDirectory(at: outDir!, withIntermediateDirectories: true)
        }
        XCUIDevice.shared.orientation = .portrait
    }

    func testS4OpenPreviewSave() throws {
        // A teardown block, not defer: an assertion failure (continueAfterFailure = false) skips
        // the rest of the test body, defers included, and the events of a failed run still count.
        addTeardownBlock { [weak self] in self?.writeEvents() }
        let lutik = XCUIApplication()
        if ProcessInfo.processInfo.environment["DEMO_SOURCE"] == "browser" {
            openFromLutikBrowser(lutik)
        } else {
            openFromFiles(lutik)
        }

        // The listing.
        let cover = lutik.row("cover.png")
        lutik.waitForArchive(cover, timeout: 20)
        settle(cover)
        mark("listing", in: lutik)
        pause(1.2)

        // The preview.
        tap(cover, "cover.png row", in: lutik)
        let preview = lutik.previewController
        XCTAssertTrue(preview.waitForExistence(timeout: 15), "no preview\n\(lutik.debugDescription)")
        let bar = lutik.previewBar("cover")
        if !bar.waitForExistence(timeout: 1) {
            // An image preview opens with its bars hidden; one tap shows them.
            pause()
            let center = preview.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            log("tap", "preview (show bars)", center.screenPoint)
            screenPoint(center.screenPoint).tap()
        }
        XCTAssertTrue(bar.waitForExistence(timeout: 5), "no preview bar\n\(lutik.debugDescription)")
        mark("preview", in: lutik)
        pause(1.2)

        // Save: the preview's share button, then Save to Files into On My iPhone.
        let share = preview.buttons.matching(NSPredicate(format: "label == %@ OR identifier CONTAINS[c] %@",
                                                         "Share", "Share")).firstMatch
        XCTAssertTrue(share.waitForExistence(timeout: 5), "no Share in the preview\n\(lutik.debugDescription)")
        tap(share, "preview Share", in: lutik)
        let saveToFiles = lutik.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "Save to Files")).firstMatch
        let viewMore = lutik.cells.matching(NSPredicate(format: "label == %@", "View More")).firstMatch
        let either = lutik.descendants(matching: .any)
            .matching(NSPredicate(format: "label IN %@", ["Save to Files", "View More"])).firstMatch
        XCTAssertTrue(either.waitForExistence(timeout: 10), "no share sheet\n\(lutik.debugDescription)")
        mark("share-sheet", in: lutik)
        if !saveToFiles.exists {
            // iOS 27's sheet shows four actions (Copy, Assign to Contact, Print, View More); the
            // rest, Save to Files among them, are under View More.
            pause()
            tap(viewMore, "share View More", in: lutik)
        }
        XCTAssertTrue(saveToFiles.waitForExistence(timeout: 10), "no Save to Files\n\(lutik.debugDescription)")
        settle(saveToFiles)
        mark("share-actions", in: lutik)
        pause()
        tap(saveToFiles, "Save to Files", in: lutik)

        let picker = lutik.filesPicker
        XCTAssertTrue(picker.waitForExistence(timeout: 10), "no Files picker\n\(lutik.debugDescription)")
        dismissKeyboardTip(in: lutik)
        mark("picker", in: lutik)
        pause()
        goToOnMyIPhone(in: lutik, bar: picker)
        mark("picker-device", in: lutik)
        pause()
        let save = picker.buttons["Save"].exists ? picker.buttons["Save"] : lutik.buttons["Save"].firstMatch
        XCTAssertTrue(save.waitForExistence(timeout: 5), "no Save in the picker\n\(lutik.debugDescription)")
        tap(save, "picker Save", in: lutik)
        XCTAssertTrue(picker.waitForNonExistence(timeout: 10), "the picker stayed up\n\(lutik.debugDescription)")
        dismissKeyboardTip(in: lutik)
        mark("saved", in: lutik)
        pause(2)
    }

    // MARK: - Opening

    /// Files > Browse > On My iPhone > project.zip, long press > Open With > Lutik. Tapping a zip
    /// in Files would expand it there.
    private func openFromFiles(_ lutik: XCUIApplication) {
        let files = XCUIApplication(bundleIdentifier: "com.apple.DocumentsApp")
        files.launch()
        pause(1.5)
        let zip = goToProjectZip(in: files)
        mark("files", in: files)
        pause()
        log("longPress", "project.zip in Files", zip.screenCenter)
        screenPoint(zip.screenCenter).press(forDuration: 1.0)
        // The context menu's Open With lists the apps that open a zip (Share's app row doesn't
        // offer Lutik on a fresh simulator).
        let openWith = files.buttons["Open With"].firstMatch
        XCTAssertTrue(openWith.waitForExistence(timeout: 5), "no Open With in the menu\n\(files.debugDescription)")
        mark("files-menu", in: files)
        pause()
        tap(openWith, "Files Open With", in: files)
        let app = files.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@ AND elementType IN %@", "Lutik",
                                  [XCUIElement.ElementType.cell.rawValue, XCUIElement.ElementType.button.rawValue]))
            .firstMatch
        XCTAssertTrue(app.waitForExistence(timeout: 10), "no Lutik under Open With\n\(files.debugDescription)")
        mark("files-open-with", in: files)
        pause()
        tap(app, "Lutik in Open With", in: files)
        XCTAssertTrue(lutik.wait(for: .runningForeground, timeout: 20), "Lutik did not come up")
    }

    /// Lutik's own document browser (the Files browser UI): Browse > On My iPhone > project.zip.
    private func openFromLutikBrowser(_ lutik: XCUIApplication) {
        lutik.launchSkippingWelcome()
        pause(1.5)
        dismissKeyboardTip(in: lutik)
        let zip = goToProjectZip(in: lutik)
        mark("browser", in: lutik)
        pause()
        tap(zip, "project.zip in the browser", in: lutik)
    }

    /// Browse > On My iPhone in a Files browser (the Files app or Lutik's), and project.zip's cell.
    /// Browse opens the last folder: in Lutik's launch browser that is the app's own folder
    /// (On My iPhone > Lutik), so go up (Browse again, else the browser's Back) and pick On My
    /// iPhone where the locations list shows (as `pickInLaunchBrowser` in AppLaunch.swift does). The browser's Back
    /// sits in its own bar: the document view's bar behind the sheet has a BackButton too.
    private func goToProjectZip(in app: XCUIApplication) -> XCUIElement {
        let zip = app.cells.matching(NSPredicate(format: "identifier BEGINSWITH %@ OR label BEGINSWITH %@",
                                                 "project.zip,", "project")).firstMatch
        if zip.waitForExistence(timeout: 3) {
            settle(zip)
            return zip
        }
        var browse = app.tabBars.buttons["Browse"].firstMatch
        if !browse.exists { browse = app.buttons["Browse"].firstMatch }
        XCTAssertTrue(browse.waitForExistence(timeout: 10), "no Browse\n\(app.debugDescription)")
        mark("recents", in: app)
        tap(browse, "Browse", in: app)
        if !zip.waitForExistence(timeout: 3) {
            let device = app.cells.matching(NSPredicate(format: "identifier BEGINSWITH %@", "DOC.sidebar.item.On My"))
                .firstMatch
            let root = app.otherElements.matching(NSPredicate(format: "identifier BEGINSWITH %@", "DOC.browsingRoot"))
                .firstMatch
            // Browse again pops to the locations list (a selected tab's tap goes to its root); the
            // browser's Back is the other way up (on the iOS 27.2 sim its tap left the launch
            // browser in Lutik's folder).
            for attempt in 0..<4 where !zip.exists && !device.exists {
                let back = root.navigationBars.buttons["BackButton"].firstMatch
                if attempt % 2 == 1, back.exists, back.isHittable {
                    tap(back, "browser Back", in: app)
                } else {
                    tap(browse, "Browse", in: app)
                }
                _ = zip.waitForExistence(timeout: 2) || device.waitForExistence(timeout: 1)
            }
            if !zip.exists {
                XCTAssertTrue(device.exists, "no On My iPhone\n\(app.debugDescription)")
                tap(device, "On My iPhone", in: app)
            }
        }
        XCTAssertTrue(zip.waitForExistence(timeout: 10), "project.zip is not listed\n\(app.debugDescription)")
        settle(zip)
        return zip
    }

    /// The Save to Files picker: to On My iPhone (iPhone lists locations under Browse).
    private func goToOnMyIPhone(in app: XCUIApplication, bar: XCUIElement) {
        let root = app.otherElements.matching(NSPredicate(format: "identifier BEGINSWITH %@",
                                                          "DOC.browsingRoot Source: com.apple.FileProvider.LocalStorage, Title: On My"))
            .firstMatch
        if root.exists { return }
        let device = app.cells.matching(NSPredicate(format: "identifier BEGINSWITH %@", "DOC.sidebar.item.On My"))
            .firstMatch
        for _ in 0..<4 where !device.waitForExistence(timeout: 2) {
            let back = bar.buttons["BackButton"]
            if back.exists {
                tap(back, "picker Back", in: app)
            } else {
                tap(app.buttons["Browse"].firstMatch, "picker Browse", in: app)
            }
        }
        XCTAssertTrue(device.exists, "no On My iPhone in the picker\n\(app.debugDescription)")
        tap(device, "picker On My iPhone", in: app)
        XCTAssertTrue(app.collectionViews["File View"].waitForExistence(timeout: 5)
                      || app.staticTexts["Folder is Empty"].exists,
                      "On My iPhone did not open\n\(app.debugDescription)")
        pause()
    }

    /// The keyboard's one-time tip ("Speed up your typing…", Continue), if it shows.
    private func dismissKeyboardTip(in app: XCUIApplication) {
        let tip = NSPredicate(format: "label BEGINSWITH %@", "Speed up your typing")
        for owner in [app, XCUIApplication(bundleIdentifier: "com.apple.springboard")] {
            guard owner.staticTexts.matching(tip).firstMatch.exists else { continue }
            let next = owner.buttons["Continue"].firstMatch
            if next.waitForExistence(timeout: 2) {
                log("tap", "keyboard tip Continue", next.screenCenter)
                screenPoint(next.screenCenter).tap()
                _ = next.waitForNonExistence(timeout: 3)
            }
        }
    }

    // MARK: - Pacing and log

    private func pause(_ seconds: TimeInterval? = nil) {
        Thread.sleep(forTimeInterval: seconds ?? beat)
    }

    /// Waits until `element` is hittable and still, so a tap lands where it is, and returns its
    /// frame (each query snapshots the app, so the tap reuses it rather than asking again).
    @discardableResult
    private func settle(_ element: XCUIElement) -> CGRect {
        let deadline = Date().addingTimeInterval(5)
        var last = element.frame
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 0.1)
            let now = element.frame
            if now == last, element.isHittable { return now }
            last = now
        }
        return last
    }

    /// A paced tap, logged with the element's centre.
    private func tap(_ element: XCUIElement, _ name: String, in app: XCUIApplication) {
        let frame = settle(element)
        pause()
        let center = CGPoint(x: frame.midX, y: frame.midY)
        log("tap", name, center)
        screenPoint(center).tap()
    }

    /// A screen point, tapped through SpringBoard: an element's own tap waits for its app to
    /// idle, and the Files app never reports its context menu or share sheet animations done
    /// (60 s stalls), which would freeze the clip.
    private func screenPoint(_ point: CGPoint) -> XCUICoordinate {
        XCUIApplication(bundleIdentifier: "com.apple.springboard")
            .coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: point.x, dy: point.y))
    }

    private func log(_ action: String, _ target: String, _ point: CGPoint?) {
        events.append(Event(action: action, target: target, epoch: Date().timeIntervalSince1970,
                            x: point.map { Double($0.x) }, y: point.map { Double($0.y) }))
    }

    /// Logs a screen state and writes the element tree next to the events.
    private func mark(_ state: String, in app: XCUIApplication) {
        log("state", state, nil)
        guard let outDir else { return }
        try? app.debugDescription.write(to: outDir.appendingPathComponent("tree-\(events.count)-\(state).txt"),
                                        atomically: true, encoding: .utf8)
    }

    private func writeEvents() {
        guard let outDir else { return }
        let scale = XCUIScreen.main.screenshot().image.scale
        let size = XCUIApplication(bundleIdentifier: "com.apple.springboard").frame.size
        let doc: [String: Any] = [
            "shot": "S4",
            "units": "points, origin top-left; pixels = points x scale",
            "scale": Double(scale),
            "screen": ["width": Double(size.width), "height": Double(size.height)],
            "events": events.map { e -> [String: Any] in
                var d: [String: Any] = ["action": e.action, "target": e.target, "epoch": e.epoch]
                if let x = e.x, let y = e.y { d["x"] = x; d["y"] = y }
                return d
            },
        ]
        if let data = try? JSONSerialization.data(withJSONObject: doc, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: outDir.appendingPathComponent("S4-events.json"))
        }
    }
}

private extension XCUIElement {
    var screenCenter: CGPoint {
        CGPoint(x: frame.midX, y: frame.midY)
    }
}
