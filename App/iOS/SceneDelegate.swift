import os
import UIKit

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    /// iOS 18+: the window's root document controller, which shows the system launch view while
    /// it has no document. Internal for tests.
    var documentVC: ArchiveDocumentViewController?
    /// iOS 17: the window's root, the full-screen browser. Internal for tests.
    var browser: DocumentBrowserController?

    private static let logger = Logger(subsystem: "com.kernir.app", category: "scenes")
    /// The user activity that asks a new window to open a file: `userInfo["handoff"]` is the key of
    /// the file's hand-off in `handoffs`.
    private static let openArchiveActivityType = "com.kernir.app.open-archive"
    /// Files on their way to a new window. The URL object stays in this process: a security-scoped
    /// URL from Files could lose its sandbox extension if it travelled in the activity itself. A
    /// nested archive's copy (#6 S4) never leaves it either: a window restored later, or an
    /// activity seen twice, finds nothing and never reopens a temporary path.
    private static var handoffs: [UUID: WindowHandoff] = [:]

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: windowScene)

        let connection = Self.connectionFiles(urls: options.urlContexts.map(\.url),
                                              activities: Array(options.userActivities))
        let nestedCopies = connection.nestedCopies
        let launchURLs = WindowOpenRoute.launchURLs(given: connection.files) {
            nestedCopies.isEmpty ? Self.fixtureURL() : nil
        }
        let launchedWithFile = !launchURLs.isEmpty || !nestedCopies.isEmpty

        let root: UIViewController
        if #available(iOS 18.0, *) {
            // The stock launch view: the document controller shows it
            // while it has no document, and archives open in place. The Welcome sheet comes up
            // over it once it is shown.
            Self.applyDebugTraits(to: window, browser: nil)
            let nav = ArchiveDocumentViewController.makeLaunchNavigation(session: session)
            let documentVC = nav.viewControllers.first as? ArchiveDocumentViewController
            documentVC?.onLaunchContentShown = { [weak documentVC] in
                guard let documentVC else { return }
                Self.presentWelcomeIfNeeded(overLaunchViewOf: documentVC, launchedWithFile: launchedWithFile)
            }
            self.documentVC = documentVC
            root = nav
        } else {
            // iOS 17 has no launch view: the full-screen browser, with archives over it.
            let browser = DocumentBrowserController()
            Self.applyDebugTraits(to: window, browser: browser)
            browser.sceneSession = session
            browser.openDocuments = { [weak self] urls in self?.open(urls) }
            browser.afterFirstAppearance = { browser in
                Self.presentWelcomeIfNeeded(over: browser, launchedWithFile: launchedWithFile)
            }
            self.browser = browser
            root = browser
        }
        window.rootViewController = root
        Self.logger.notice("""
            Window \(session.persistentIdentifier, privacy: .public): root \
            \(String(describing: type(of: root)), privacy: .public)
            """)
        self.window = window
        window.makeKeyAndVisible()
        Self.closeOtherWindows(keeping: session)
        Self.closeIfBroughtUpToClose(session)

        Self.applyDebugEngine()

        open(launchURLs)
        nestedCopies.forEach(openNestedCopy)
    }

    /// The one-time Welcome sheet, over the first window that comes up without a file
    /// (`WelcomeSheetGate`). A window launched to open a file leaves it for a later launch. The
    /// sheet is marked seen once it has appeared, not here: a present that never comes up doesn't
    /// use it up.
    private static func presentWelcomeIfNeeded(over browser: DocumentBrowserController, launchedWithFile: Bool) {
        let settings = WelcomeSettings()
        guard !WelcomeSheet.isUnitTestHost,
              WelcomeSheetGate.shared.claim(settings: settings, launchedWithFile: launchedWithFile,
                                            browserIsCovered: browser.presentedViewController != nil) else { return }
        logger.notice("Presenting the Welcome sheet")
        let sheet = WelcomeSheet.makeController(settings: settings)
        browser.welcomeSheet = sheet
        browser.present(sheet, animated: true)
    }

    /// iOS 18+: the one-time Welcome sheet over the launch view, the first time it is shown with
    /// no document (`LaunchHeaderView.onContentShown`); same rules as over the iOS 17 browser.
    private static func presentWelcomeIfNeeded(overLaunchViewOf documentVC: ArchiveDocumentViewController,
                                               launchedWithFile: Bool) {
        let settings = WelcomeSettings()
        guard !WelcomeSheet.isUnitTestHost, documentVC.document == nil,
              WelcomeSheetGate.shared.claim(settings: settings, launchedWithFile: launchedWithFile,
                                            browserIsCovered: false) else { return }
        logger.notice("Presenting the Welcome sheet over the launch view")
        presentWelcome(WelcomeSheet.makeController(settings: settings), overLaunchViewOf: documentVC)
    }

    /// Presents `sheet` from the top of the window's presented chain; a document arriving takes it
    /// away (`ArchiveDocumentViewController.welcomeSheet`). Internal for tests.
    static func presentWelcome(_ sheet: UIViewController, overLaunchViewOf documentVC: ArchiveDocumentViewController) {
        guard let root = documentVC.viewIfLoaded?.window?.rootViewController ?? documentVC.navigationController else {
            return
        }
        var top = root
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        documentVC.welcomeSheet = sheet
        top.present(sheet, animated: true)
    }

    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        open(URLContexts.map(\.url))
    }

    /// Each window saves its own document when it leaves the screen, even while the app stays
    /// active in another window. Its screens hear of it (the Info sheet stops its checksum).
    func sceneDidEnterBackground(_ scene: UIScene) {
        currentDocument?.saveForBackground()
        if let documentVC {
            documentVC.windowDidEnterBackground()
        } else {
            browser?.windowDidEnterBackground()
        }
    }

    /// The window is gone (closed, or its scene released): save and close its document. A nested
    /// archive (#6) over it goes first, its edits dropped: no one is left to ask. What reads the archive
    /// or waits to act on it ends first (`ArchiveDocumentViewController.cancelWorkForDisconnect`).
    func sceneDidDisconnect(_ scene: UIScene) {
        let sessionID = scene.session.persistentIdentifier
        if let documentVC {
            documentVC.closeNestedChild(interactive: false)
            documentVC.cancelWorkForDisconnect()
            guard let document = documentVC.document as? ArchiveDocument else { return }
            // The close takes the document out of UIKit's user-activity registry on a background
            // queue: the controller leaves it on the main thread first (`ArchiveDocumentViewController.document`).
            documentVC.userActivity = nil
            OpenDocuments.close(document, sessionID: sessionID)
        } else {
            browser?.closeForDisconnect(sessionID: sessionID)
        }
    }

    /// The document this window shows, on either root.
    private var currentDocument: ArchiveDocument? {
        if let documentVC { return documentVC.document as? ArchiveDocument }
        return browser?.presentedDocument
    }

    /// The first file opens in this window, each further one in a new window. One already open
    /// in a window brings that window forward instead (`OpenDocuments.activateWindow`).
    private func open(_ urls: [URL]) {
        guard let route = WindowOpenRoute(urls: urls) else { return }
        if let documentVC {
            open(route.here, in: documentVC)
        } else {
            browser?.present(documentAt: route.here)
        }
        let session = window?.windowScene?.session
        for url in route.newWindows where !OpenDocuments.activateWindow(showing: url, from: session) {
            openInNewWindow(url)
        }
    }

    /// iOS 18+: the file replaces whatever the window shows, in place (Open In while an archive
    /// is open). Its own earlier document still closing (Back, then Open In) is let finish first:
    /// its save must land before the file opens again. A nested archive (#6) over the shown one
    /// closes first as its Done does, asking about unsaved edits; its Cancel keeps it, and the
    /// file doesn't open.
    private func open(_ url: URL, in documentVC: ArchiveDocumentViewController) {
        let session = window?.windowScene?.session
        guard !OpenDocuments.activateWindow(showing: url, from: session) else { return }
        OpenDocuments.whenClosed(url) { [weak documentVC] in
            documentVC?.closeNestedChild(interactive: true) { [weak documentVC] in
                guard let documentVC else { return }
                // Another window may have opened the file meanwhile: the setter would decline (and
                // bring that window forward), so this window keeps its archive and its folders.
                guard !OpenDocuments.activateWindow(showing: url, from: documentVC.sceneSession) else { return }
                documentVC.navigationController?.popToRootViewController(animated: false)
                documentVC.document = ArchiveDocument(fileURL: url)
            }
        }
    }

    /// Where the device has one window (iPhone) the file isn't opened: a new scene there would
    /// take this window's place.
    private func openInNewWindow(_ url: URL) {
        guard UIApplication.shared.supportsMultipleScenes else {
            Self.logger.error("One window only: not opening another archive")
            return
        }
        Self.activateNewWindow(for: WindowHandoff(url: url, isNestedCopy: false))
    }

    /// "Open in New Window" (#6 S4): the nested archive whose own copy is at `copy` opens in a new
    /// window (`openNestedCopy` there), which then owns the copy. With one window only, or when the
    /// window can't be opened, the copy goes (the task returned ends once it is gone).
    /// `supportsMultipleScenes` is internal for tests.
    @discardableResult
    static func openNestedCopyInNewWindow(
        _ copy: URL, supportsMultipleScenes: Bool = UIApplication.shared.supportsMultipleScenes
    ) -> Task<Void, Never>? {
        guard supportsMultipleScenes else {
            logger.error("One window only: not opening a nested archive in another")
            return NestedArchiveCopy.remove(copy)
        }
        activateNewWindow(for: WindowHandoff(url: copy, isNestedCopy: true))
        return nil
    }

    /// Asks for a new window with `handoff` (`handoffActivity`). A request that fails takes its
    /// hand-off back; a nested archive's copy then goes.
    private static func activateNewWindow(for handoff: WindowHandoff) {
        let activity = handoffActivity(for: handoff)
        let key = activity.userInfo?["handoff"] as? String
        var request = UISceneSessionActivationRequest(role: .windowApplication)
        request.userActivity = activity
        UIApplication.shared.activateSceneSession(for: request) { error in
            logger.error("Cannot open a new window: \(error.localizedDescription, privacy: .public)")
            Task { @MainActor in takeBackHandoff(key: key) }
        }
    }

    /// A new window that could not be opened: its hand-off (`key`, as in the activity) is taken
    /// back, and a nested archive's copy goes (the task returned ends once it is gone). Internal for
    /// tests.
    @discardableResult
    static func takeBackHandoff(key: String?) -> Task<Void, Never>? {
        guard let id = key.flatMap(UUID.init(uuidString:)),
              let taken = handoffs.removeValue(forKey: id), taken.isNestedCopy else { return nil }
        return NestedArchiveCopy.remove(taken.url)
    }

    /// The activity that asks a new window to open `handoff`: it carries only the key of the hand-off
    /// kept in this process (`handoffs`), and is not offered to Handoff. Internal for tests.
    static func handoffActivity(for handoff: WindowHandoff) -> NSUserActivity {
        let id = UUID()
        handoffs[id] = handoff
        let activity = NSUserActivity(activityType: openArchiveActivityType)
        activity.userInfo = ["handoff": id.uuidString]
        activity.isEligibleForHandoff = false
        return activity
    }

    /// Takes the hand-off a new window was asked to open out of `handoffs`. Without it (a stale
    /// activity) the window shows the launch view (iOS 17: the browser). Internal for tests.
    static func takeHandoff(from activity: NSUserActivity) -> WindowHandoff? {
        guard activity.activityType == openArchiveActivityType else { return nil }
        guard let id = (activity.userInfo?["handoff"] as? String).flatMap(UUID.init(uuidString:)),
              let handoff = handoffs.removeValue(forKey: id) else {
            logger.error("A new window was asked to open a file that is no longer handed off")
            return nil
        }
        return handoff
    }

    /// What a new window was connected with: files to open (`urls`, Open In; plain hand-offs) and
    /// nested archives' copies to open as such ("Open in New Window"). Internal for tests.
    static func connectionFiles(urls: [URL], activities: [NSUserActivity]) -> (files: [URL], nestedCopies: [URL]) {
        let handed = activities.compactMap(takeHandoff(from:))
        return (urls + handed.filter { !$0.isNestedCopy }.map(\.url),
                handed.filter(\.isNestedCopy).map(\.url))
    }

    /// A nested archive's copy handed to this window (#6 S4, iOS 18+): full screen over the launch
    /// view as a nested archive (`ArchiveDocumentViewController.presentNestedArchive`), which owns
    /// the copy; Done brings the launch view back, and the window going away closes it
    /// (`sceneDidDisconnect`). No launch root (iOS 17's browser never asks): the copy goes.
    /// Internal for tests.
    func openNestedCopy(_ copy: URL) {
        guard let documentVC else {
            Self.logger.error("No launch view to open a nested archive over; its copy goes")
            NestedArchiveCopy.remove(copy)
            return
        }
        documentVC.presentNestedArchive(at: copy)
    }

    /// DEBUG only, for UI tests:
    /// - `-KernirFailSave` makes every save fail after three seconds, long enough for a UI test
    ///   to see the progress sheet before the failed-save alert.
    /// - `-KernirSlowExtract [seconds]` makes every extraction (preview, share, extract) wait that
    ///   long first, 1.5 s by default, so the progress sheet comes up before the preview or share sheet.
    private static func applyDebugEngine() {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        var engine = DocumentEngine.live
        if args.contains("-KernirFailSave") {
            engine.write = { _, _, _, _, _, _ in
                try await Task.sleep(for: .seconds(3))
                throw CocoaError(.fileWriteNoPermission)
            }
        }
        if let i = args.firstIndex(of: "-KernirSlowExtract") {
            let seconds = args.indices.contains(i + 1) ? Double(args[i + 1]) : nil
            engine = engine.slowingExtraction(by: .seconds(seconds ?? 1.5))
        }
        ArchiveDocument.engine = engine
        #endif
    }

    /// DEBUG only, for UI tests: `-KernirCompactWidth` makes every window compact width, as in
    /// Split View or Slide Over, so an iPad runs its compact layout at full size. The override is
    /// on the window, before it has a root: on the scene (iOS 26.5 sim) it changes nothing, and on
    /// the root view controller the bar folds but sheets stay form sheets. iOS 17: the archive
    /// presented over the browser gets its own (`DocumentBrowserController.forcesCompactWidth`).
    private static func applyDebugTraits(to window: UIWindow, browser: DocumentBrowserController?) {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-KernirCompactWidth") {
            window.traitOverrides.horizontalSizeClass = .compact
            browser?.forcesCompactWidth = true
        }
        #endif
    }

    #if DEBUG
    /// The close-other-windows hook has run.
    private static var didCloseOtherWindows = false
    /// The close-other-windows hook has finished: it brings up no more windows, queues no late
    /// close errors, re-fronts the kept window, and attempts the marker write at most once.
    private static var didFinishClosingOtherWindows = false
    /// The window the close-other-windows hook keeps, by persistent ID.
    private static var keptWindowID: String?
    /// Windows the hook brings up to close them, in order, by persistent ID; the first is the one under way.
    private static var windowsToBringUpAndClose: [String] = []
    /// Every window the hook has queued to bring up: one that connects closes, also after its step
    /// timed out or its activation reported an error.
    private static var windowsEverQueued: Set<String> = []
    /// The window brought up and not yet connected, and its step's number (for its timeout).
    private static var windowBeingBroughtUp: String?
    private static var bringUpStep = 0
    /// Until then the hook waits for other windows to go (closes under way, close errors still to
    /// come); past it the hook finishes with what is left. Pushed back after each step.
    private static var closeOtherWindowsDeadline = Date.distantFuture
    /// A wait for other windows to go is scheduled.
    private static var closeOtherWindowsCheckScheduled = false
    /// How long a window brought up has to connect before the hook moves on.
    private static let bringUpTimeout: TimeInterval = 5
    /// How long the hook waits, with nothing under way, for other windows to go.
    private static let closeOtherWindowsSettleTime: TimeInterval = 10
    #endif

    /// DEBUG only, for UI tests: `-KernirCloseOtherWindows` closes every other window (scene
    /// session) when the app launches, for the first window only. A two-window test uses it to
    /// leave one window behind whatever its outcome: sessions outlive the app, and leftovers
    /// change which one the next launch restores. iPadOS 26+ can't close a hidden window, one with
    /// no scene ("No scene handles found for provided persistence IDs", iPad iOS 27.2 sim): the hook
    /// brings each such window up, one at a time, closes it once connected
    /// (`closeIfBroughtUpToClose`), and at the end brings the kept window forward again. A window
    /// that doesn't connect within `bringUpTimeout` is left for the next. Once no other window is
    /// left (or after `closeOtherWindowsSettleTime` with nothing under way) the hook has finished:
    /// with `-KernirCloseOtherWindowsDone <absolute path>` it then writes the number of open
    /// sessions to that file, for a UI test to wait for.
    private static func closeOtherWindows(keeping session: UISceneSession) {
        #if DEBUG
        guard !didCloseOtherWindows, ProcessInfo.processInfo.arguments.contains("-KernirCloseOtherWindows") else {
            return
        }
        didCloseOtherWindows = true
        keptWindowID = session.persistentIdentifier
        closeOtherWindowsDeadline = Date().addingTimeInterval(closeOtherWindowsSettleTime)
        for other in UIApplication.shared.openSessions where other != session {
            let id = other.persistentIdentifier
            UIApplication.shared.requestSceneSessionDestruction(other, options: nil) { error in
                logger.notice("""
                    Closing window \(id, privacy: .public) failed (\(error.localizedDescription, privacy: .public)): \
                    bringing it up to close it
                    """)
                Task { @MainActor in
                    guard !didFinishClosingOtherWindows, !windowsEverQueued.contains(id) else { return }
                    windowsEverQueued.insert(id)
                    windowsToBringUpAndClose.append(id)
                    bringUpNextWindowToClose()
                }
            }
        }
        bringUpNextWindowToClose()
        #endif
    }

    #if DEBUG
    /// The hook's next step: brings up the first of `windowsToBringUpAndClose`, with a timeout;
    /// with none queued, waits for other windows to go; then finishes (`finishClosingOtherWindows`).
    private static func bringUpNextWindowToClose() {
        guard !didFinishClosingOtherWindows, windowBeingBroughtUp == nil else { return }
        let sessions = UIApplication.shared.openSessions
        while let id = windowsToBringUpAndClose.first, !sessions.contains(where: { $0.persistentIdentifier == id }) {
            windowsToBringUpAndClose.removeFirst()
        }
        if let id = windowsToBringUpAndClose.first,
           let session = sessions.first(where: { $0.persistentIdentifier == id }) {
            windowBeingBroughtUp = id
            bringUpStep += 1
            let step = bringUpStep
            UIApplication.shared.activateSceneSession(for: UISceneSessionActivationRequest(session: session)) { error in
                Task { @MainActor in
                    // A window that connected and closed reports its activation failed too: skip it.
                    guard windowBeingBroughtUp == id, bringUpStep == step else { return }
                    logger.error("Bringing up window \(id, privacy: .public) to close it failed: \(error.localizedDescription, privacy: .public)")
                    endBringUpStep(of: id)
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + bringUpTimeout) {
                MainActor.assumeIsolated {
                    guard windowBeingBroughtUp == id, bringUpStep == step else { return }
                    logger.error("Window \(id, privacy: .public) didn't connect after being brought up: moving on")
                    endBringUpStep(of: id)
                }
            }
            return
        }
        let othersLeft = sessions.contains { $0.persistentIdentifier != keptWindowID }
        if othersLeft, Date() < closeOtherWindowsDeadline {
            guard !closeOtherWindowsCheckScheduled else { return }
            closeOtherWindowsCheckScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                MainActor.assumeIsolated {
                    closeOtherWindowsCheckScheduled = false
                    bringUpNextWindowToClose()
                }
            }
            return
        }
        finishClosingOtherWindows(sessions: sessions)
    }

    /// Ends the step under way for `id` (it connected, failed or timed out) and goes on to the next.
    private static func endBringUpStep(of id: String) {
        windowsToBringUpAndClose.removeAll { $0 == id }
        if windowBeingBroughtUp == id { windowBeingBroughtUp = nil }
        closeOtherWindowsDeadline = Date().addingTimeInterval(closeOtherWindowsSettleTime)
        bringUpNextWindowToClose()
    }

    /// Brings the kept window forward if the hook brought up any other (else it never left the
    /// front) and writes the open-session count to `-KernirCloseOtherWindowsDone`'s file. Runs once.
    private static func finishClosingOtherWindows(sessions: Set<UISceneSession>) {
        guard !didFinishClosingOtherWindows else { return }
        didFinishClosingOtherWindows = true
        if !windowsEverQueued.isEmpty {
            if let kept = sessions.first(where: { $0.persistentIdentifier == keptWindowID }) {
                UIApplication.shared.activateSceneSession(for: UISceneSessionActivationRequest(session: kept)) { error in
                    logger.error("Bringing the kept window forward failed: \(error.localizedDescription, privacy: .public)")
                }
            } else {
                logger.error("The kept window is gone")
            }
        }
        logger.notice("Closing other windows finished: \(sessions.count, privacy: .public) open sessions")
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-KernirCloseOtherWindowsDone"), args.indices.contains(i + 1) else { return }
        do {
            try String(sessions.count).write(toFile: args[i + 1], atomically: true, encoding: .utf8)
        } catch {
            logger.error("Writing the close-other-windows marker failed: \(error.localizedDescription, privacy: .public)")
        }
    }
    #endif

    /// DEBUG only: a window the close-other-windows hook queued to bring up closes once connected
    /// (also one whose step timed out or failed first), and the hook goes on to the next. One that
    /// connects after the hook finished still closes (it is never the kept window, and leaving it
    /// would leave the stray window the hook exists to remove), but brings up nothing further.
    private static func closeIfBroughtUpToClose(_ session: UISceneSession) {
        #if DEBUG
        let id = session.persistentIdentifier
        guard windowsEverQueued.contains(id) else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                UIApplication.shared.requestSceneSessionDestruction(session, options: nil) { error in
                    logger.error("Closing window \(id, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
                }
                endBringUpStep(of: id)
            }
        }
        #endif
    }

    #if DEBUG
    /// DEBUG only, for UI tests: `-KernirExtractDestination <absolute path>` is the folder Extract
    /// uses instead of asking in the Files picker. The path is used as given (no copy, no container).
    static let extractDestination: URL? = {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-KernirExtractDestination"), args.indices.contains(i + 1) else { return nil }
        return URL(fileURLWithPath: args[i + 1], isDirectory: true)
    }()
    #endif

    #if DEBUG
    /// The fixture hook has run: a second window would delete and re-copy the file the first has open.
    private static var didOpenFixture = false
    #endif

    /// DEBUG only: `-KernirOpenFixture <absolute path>` copies the file into Documents and returns
    /// the copy, with no remembered Mac metadata answer. For the first window only.
    private static func fixtureURL() -> URL? {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        guard !didOpenFixture, let i = args.firstIndex(of: "-KernirOpenFixture"), args.indices.contains(i + 1) else {
            return nil
        }
        didOpenFixture = true
        let source = URL(fileURLWithPath: args[i + 1])
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let copy = documents.appendingPathComponent(source.lastPathComponent)
        do {
            try? FileManager.default.removeItem(at: copy)
            try FileManager.default.copyItem(at: source, to: copy)
            // A fresh copy asks Save's Mac metadata question again: a previous run's answer for
            // this path could match it (a Keep matches the creation date, which the copy keeps).
            MacMetadataChoiceStore.shared.forget(copy)
            return copy
        } catch {
            return nil
        }
        #else
        return nil
        #endif
    }
}

/// A file on its way to a new window (`SceneDelegate.handoffActivity`): an archive to open, or a
/// nested archive's own copy (#6 S4) to open as a nested archive.
struct WindowHandoff: Equatable {
    let url: URL
    let isNestedCopy: Bool
}
