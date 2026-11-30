import Foundation
import Testing
import UIKit
@testable import Kernir

/// #6 S4: "Open in New Window" for a nested archive on iPad. Where it is offered, and the hand-off
/// that carries the copy to the new window (`SceneDelegate.handoffActivity` / `takeHandoff`).
@MainActor struct NestedArchiveWindowTests {
    private let copy = URL(fileURLWithPath: "/tmp/Kernir-Nested-\(UUID().uuidString)/inner.zip")

    /// Only an iPad with multiple windows; never an iPhone, nor an iPad limited to one window.
    @Test func offeredOnlyOnIPadWithMultipleWindows() {
        var iOS18 = false
        if #available(iOS 18.0, *) { iOS18 = true }
        #expect(NestedArchiveWindow.isOffered(supportsMultipleScenes: true, idiom: .pad) == iOS18)
        #expect(!NestedArchiveWindow.isOffered(supportsMultipleScenes: false, idiom: .pad))
        #expect(!NestedArchiveWindow.isOffered(supportsMultipleScenes: true, idiom: .phone))
        #expect(!NestedArchiveWindow.isOffered(supportsMultipleScenes: false, idiom: .phone))
    }

    /// The activity carries a key, never the copy's path: taken once in the new window, it says the
    /// file is a nested archive's copy; a second take (a restored or stale activity) finds nothing.
    @Test func nestedHandoffRoundTripsOnceWithoutThePath() throws {
        let handoff = WindowHandoff(url: copy, isNestedCopy: true)
        let activity = SceneDelegate.handoffActivity(for: handoff)
        #expect(activity.activityType == "com.kernir.app.open-archive")
        let values = (activity.userInfo ?? [:]).values.map { "\($0)" }
        #expect(!values.contains { $0.contains("Kernir-Nested-") || $0.contains("inner.zip") })
        #expect(!activity.isEligibleForHandoff)

        #expect(SceneDelegate.takeHandoff(from: activity) == handoff)
        #expect(SceneDelegate.takeHandoff(from: activity) == nil)
    }

    /// A plain file handed to a new window stays a plain file; another activity type is not a hand-off.
    @Test func plainHandoffAndOtherActivities() {
        let file = URL(fileURLWithPath: "/OpenInWindow-\(UUID().uuidString)/a.zip")
        let activity = SceneDelegate.handoffActivity(for: WindowHandoff(url: file, isNestedCopy: false))
        #expect(SceneDelegate.takeHandoff(from: activity) == WindowHandoff(url: file, isNestedCopy: false))

        let other = NSUserActivity(activityType: "com.example.other")
        other.userInfo = activity.userInfo
        #expect(SceneDelegate.takeHandoff(from: other) == nil)
    }

    /// A new window's connection: URL contexts and plain hand-offs are files to open; a nested hand-off
    /// is a copy to open as a nested archive; a stale one is nothing.
    @Test func connectionSplitsFilesFromNestedCopies() {
        let opened = URL(fileURLWithPath: "/OpenInWindow-\(UUID().uuidString)/opened.zip")
        let handed = URL(fileURLWithPath: "/OpenInWindow-\(UUID().uuidString)/handed.zip")
        let stale = SceneDelegate.handoffActivity(for: WindowHandoff(url: handed, isNestedCopy: false))
        _ = SceneDelegate.takeHandoff(from: stale)
        let activities = [
            SceneDelegate.handoffActivity(for: WindowHandoff(url: copy, isNestedCopy: true)),
            SceneDelegate.handoffActivity(for: WindowHandoff(url: handed, isNestedCopy: false)),
            stale,
        ]

        let connection = SceneDelegate.connectionFiles(urls: [opened], activities: activities)

        #expect(connection.files == [opened, handed])
        #expect(connection.nestedCopies == [copy])
    }

    /// A nested archive's real copy of `zip/deflate.zip`, in a test folder of its own (returned).
    private func makeRealCopy() async throws -> (copy: URL, folder: URL) {
        let source = try Fixture.copy("zip/deflate.zip")
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("NestedWindowHandoff-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return (try await NestedArchiveCopy.make(from: source, name: "inner.zip", in: folder), folder)
    }

    /// One window only: no new window is asked for, and the copy goes.
    @Test(.timeLimit(.minutes(1))) func oneWindowRemovesTheCopy() async throws {
        let (copy, folder) = try await makeRealCopy()
        defer { try? FileManager.default.removeItem(at: folder) }

        let removal = try #require(SceneDelegate.openNestedCopyInNewWindow(copy, supportsMultipleScenes: false))
        await removal.value
        #expect(!FileManager.default.fileExists(atPath: copy.deletingLastPathComponent().path))
    }

    /// A new window that can't be opened takes its hand-off back: the new window would find nothing,
    /// and a nested archive's copy goes. A plain file's hand-off goes too, the file stays.
    @Test(.timeLimit(.minutes(1))) func failedNewWindowTakesTheHandoffBack() async throws {
        let (copy, folder) = try await makeRealCopy()
        defer { try? FileManager.default.removeItem(at: folder) }
        let nested = SceneDelegate.handoffActivity(for: WindowHandoff(url: copy, isNestedCopy: true))

        let removal = try #require(SceneDelegate.takeBackHandoff(key: nested.userInfo?["handoff"] as? String))
        await removal.value
        #expect(SceneDelegate.takeHandoff(from: nested) == nil)
        #expect(!FileManager.default.fileExists(atPath: copy.deletingLastPathComponent().path))

        let file = try Fixture.copy("zip/deflate.zip")
        let plain = SceneDelegate.handoffActivity(for: WindowHandoff(url: file, isNestedCopy: false))
        #expect(SceneDelegate.takeBackHandoff(key: plain.userInfo?["handoff"] as? String) == nil)
        #expect(SceneDelegate.takeHandoff(from: plain) == nil)
        #expect(FileManager.default.fileExists(atPath: file.path))

        #expect(SceneDelegate.takeBackHandoff(key: nil) == nil)
        #expect(SceneDelegate.takeBackHandoff(key: "not-a-key") == nil)
    }
}

/// #6 S4: the nested-archive window (iOS 18+): the copy comes up over the launch view as a nested
/// archive, Done brings the launch view back, and the window going away removes the copy. Part of
/// the serialized `OpenDocumentsTests`: windows on the host's scene.
extension OpenDocumentsTests {
    /// A nested archive's copy of `zip/deflate.zip` in a fresh folder of its own.
    private func makeWindowCopy() async throws -> URL {
        let source = try Fixture.copy("zip/deflate.zip")
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("NestedWindowTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try await NestedArchiveCopy.make(from: source, name: "inner.zip", in: folder)
    }

    private func waitForWindow(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        for _ in 0..<500 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(condition(), "timed out", sourceLocation: sourceLocation)
    }

    /// A new window's launch root on the host's scene, with its scene delegate.
    @available(iOS 18.0, *)
    private func makeLaunchWindow() throws -> (UIWindow, SceneDelegate, ArchiveDocumentViewController, UIWindowScene) {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let nav = ArchiveDocumentViewController.makeLaunchNavigation(session: scene.session)
        let launchVC = try #require(nav.viewControllers.first as? ArchiveDocumentViewController)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = nav
        window.isHidden = false
        let delegate = SceneDelegate()
        delegate.documentVC = launchVC
        return (window, delegate, launchVC, scene)
    }

    /// The copy opens over the launch view in a controller marked a nested copy before its document;
    /// the window going away (`sceneDidDisconnect`) closes it and removes the copy.
    @available(iOS 18.0, *)
    @Test(.timeLimit(.minutes(1))) func nestedWindowOpensCopyAndRemovesItOnDisconnect() async throws {
        let (window, delegate, launchVC, scene) = try makeLaunchWindow()
        let copy = try await makeWindowCopy()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            try? FileManager.default.removeItem(at: copy.deletingLastPathComponent().deletingLastPathComponent())
        }

        delegate.openNestedCopy(copy)
        let nav = try #require(launchVC.nestedNavigation)
        try await waitForWindow { nav.presentingViewController != nil && !nav.isBeingPresented }
        let child = try #require(launchVC.nestedChild)
        #expect(child.isNestedCopy)
        let document = try #require(child.document as? ArchiveDocument)
        #expect(document.isNestedCopy)
        #expect(document.fileURL.standardizedFileURL == copy.standardizedFileURL)
        #expect(OpenDocuments.sessionID(for: copy) == nil)
        #expect(launchVC.document == nil)
        #expect(!launchVC.isNestedCopy)
        try await waitForWindow { document.documentState == .normal }

        delegate.sceneDidDisconnect(scene)
        #expect(launchVC.nestedNavigation == nil)
        #expect(child.document == nil)
        // The nested controller's dismissal ends before the window is torn down (`defer`).
        try await waitForWindow { launchVC.navigationController?.presentedViewController == nil }
        await document.closedByController()
        try await waitForWindow { !FileManager.default.fileExists(atPath: copy.deletingLastPathComponent().path) }
    }

    /// The window going away ends what the nested archive over it runs too (its `cancelWorkForDisconnect`),
    /// before its document goes: nothing is left to tap the progress sheet's Cancel.
    @available(iOS 18.0, *)
    @Test(.timeLimit(.minutes(1))) func nestedChildOperationEndsOnDisconnect() async throws {
        let (window, delegate, launchVC, scene) = try makeLaunchWindow()
        let copy = try await makeWindowCopy()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            try? FileManager.default.removeItem(at: copy.deletingLastPathComponent().deletingLastPathComponent())
        }

        delegate.openNestedCopy(copy)
        let nav = try #require(launchVC.nestedNavigation)
        try await waitForWindow { nav.presentingViewController != nil && !nav.isBeingPresented }
        let child = try #require(launchVC.nestedChild)
        let document = try #require(child.document as? ArchiveDocument)
        try await waitForWindow { document.documentState == .normal && child.screenState != nil }
        let state = try #require(child.screenState)
        let operation = Task { @MainActor in
            try await state.perform("Waiting") { _ in try await Task.sleep(for: .seconds(30)) }
        }
        try await waitForWindow { state.progress != nil }

        let started = ContinuousClock.now
        delegate.sceneDidDisconnect(scene)
        #expect(child.document == nil)
        await #expect(throws: CancellationError.self) { try await operation.value }
        #expect(ContinuousClock.now - started < .seconds(10))
        try await waitForWindow { launchVC.navigationController?.presentedViewController == nil }
        await document.closedByController()
        try await waitForWindow { !FileManager.default.fileExists(atPath: copy.deletingLastPathComponent().path) }
    }

    /// The window going to the background reaches the nested archive over it too
    /// (`ArchiveDocumentViewController.windowDidEnterBackground`): its Info sheet stops its checksum.
    @available(iOS 18.0, *)
    @Test(.timeLimit(.minutes(1))) func nestedChildCountsTheWindowGoingToTheBackground() async throws {
        let (window, delegate, launchVC, scene) = try makeLaunchWindow()
        let copy = try await makeWindowCopy()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            try? FileManager.default.removeItem(at: copy.deletingLastPathComponent().deletingLastPathComponent())
        }

        delegate.openNestedCopy(copy)
        let nav = try #require(launchVC.nestedNavigation)
        try await waitForWindow { nav.presentingViewController != nil && !nav.isBeingPresented }
        let child = try #require(launchVC.nestedChild)
        let document = try #require(child.document as? ArchiveDocument)
        try await waitForWindow { document.documentState == .normal && child.screenState != nil }
        let state = try #require(child.screenState)
        #expect(state.backgroundings == 0)
        delegate.sceneDidEnterBackground(scene)
        #expect(state.backgroundings == 1)

        delegate.sceneDidDisconnect(scene)
        try await waitForWindow { launchVC.navigationController?.presentedViewController == nil }
        await document.closedByController()
        try await waitForWindow { !FileManager.default.fileExists(atPath: copy.deletingLastPathComponent().path) }
    }

    /// Done in the nested-archive window: the copy closes and goes, and the launch view is back, an
    /// ordinary one (not a nested copy's).
    @available(iOS 18.0, *)
    @Test(.timeLimit(.minutes(1))) func nestedWindowDoneBringsTheLaunchViewBack() async throws {
        let (window, delegate, launchVC, _) = try makeLaunchWindow()
        let copy = try await makeWindowCopy()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            try? FileManager.default.removeItem(at: copy.deletingLastPathComponent().deletingLastPathComponent())
        }

        delegate.openNestedCopy(copy)
        let nav = try #require(launchVC.nestedNavigation)
        try await waitForWindow { nav.presentingViewController != nil && !nav.isBeingPresented }
        let child = try #require(launchVC.nestedChild)
        let document = try #require(child.document as? ArchiveDocument)
        try await waitForWindow { document.documentState == .normal && child.screenState != nil }

        try #require(child.screenState).requestDone()
        try await waitForWindow { launchVC.nestedNavigation == nil && launchVC.navigationController?.presentedViewController == nil }
        #expect(launchVC.nestedNavigation == nil)
        #expect(launchVC.document == nil)
        #expect(!launchVC.isNestedCopy)
        await document.closedByController()
        try await waitForWindow { !FileManager.default.fileExists(atPath: copy.deletingLastPathComponent().path) }
    }

    /// No launch root to present it (iOS 17's browser, or the window gone): the copy goes.
    @Test(.timeLimit(.minutes(1))) func nestedCopyWithNowhereToOpenIsRemoved() async throws {
        let copy = try await makeWindowCopy()
        defer { try? FileManager.default.removeItem(at: copy.deletingLastPathComponent().deletingLastPathComponent()) }

        SceneDelegate().openNestedCopy(copy)
        try await waitForWindow { !FileManager.default.fileExists(atPath: copy.deletingLastPathComponent().path) }
    }
}
