import Foundation
import Testing
import UIKit
@testable import Kernir

/// #6 S2: the nested archive's controller (`ArchiveDocumentViewController.isNestedCopy`) and its
/// parent's `presentNestedArchive` / `closeNestedChild`. Part of the serialized `OpenDocumentsTests`
/// because the parent registers under the host's session.
extension OpenDocumentsTests {
    /// A nested archive's copy of `zip/deflate.zip` in a fresh folder of its own.
    private func makeNestedCopy(name: String = "inner.zip") async throws -> URL {
        let source = try Fixture.copy("zip/deflate.zip")
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("NestedVCTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try await NestedArchiveCopy.make(from: source, name: name, in: folder)
    }

    /// Polls until `condition` holds, for up to about five seconds; a test fails if it never does.
    private func waitFor(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        for _ in 0..<500 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(condition(), "timed out", sourceLocation: sourceLocation)
    }

    /// The nested controller marks its document a nested copy, never registers it (even with a
    /// session), and removes the copy once the document it let go of has closed.
    @Test(.timeLimit(.minutes(1))) func nestedCopyIsUnregisteredAndRemovedOnceClosed() async throws {
        let session = try #require(UIApplication.shared.openSessions.first)
        let copy = try await makeNestedCopy()
        defer { try? FileManager.default.removeItem(at: copy.deletingLastPathComponent().deletingLastPathComponent()) }
        let document = ArchiveDocument(fileURL: copy)
        #expect(await document.openOnMain())
        let docVC = ArchiveDocumentViewController(document: nil)
        docVC.isNestedCopy = true
        docVC.sceneSession = session
        defer { OpenDocuments.forget(sessionID: session.persistentIdentifier) }

        docVC.document = document
        #expect(document.isNestedCopy)
        #expect(OpenDocuments.sessionID(for: copy) == nil)

        docVC.document = nil
        await document.closedByController()
        // Removed off the main thread.
        try await waitFor { !FileManager.default.fileExists(atPath: copy.deletingLastPathComponent().path) }
    }

    /// The window going away (`closeNestedChild(interactive: false)`): the nested archive's edits are
    /// dropped, it goes off screen, `then` runs at once, and its copy goes once its document closed.
    @Test(.timeLimit(.minutes(1))) func nonInteractiveCloseDiscardsTheNestedArchive() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let parentDocument = ArchiveDocument(fileURL: try Fixture.copy("zip/deflate.zip"))
        #expect(await parentDocument.openOnMain())
        let parent = ArchiveDocumentViewController(document: nil)
        parent.document = parentDocument
        let window = UIWindow(windowScene: scene)
        window.rootViewController = ArchiveNavigationController(rootViewController: parent)
        window.isHidden = false
        let copy = try await makeNestedCopy()
        defer { try? FileManager.default.removeItem(at: copy.deletingLastPathComponent().deletingLastPathComponent()) }

        parent.presentNestedArchive(at: copy)
        let nav = try #require(parent.nestedNavigation)
        try await waitFor { nav.presentingViewController != nil && !nav.isBeingPresented }
        let child = try #require(parent.nestedChild)
        #expect(child.isNestedCopy)
        let childDocument = try #require(child.document as? ArchiveDocument)
        try await waitFor { childDocument.documentState == .normal }
        childDocument.updateChangeCount(.done)
        try await waitFor { childDocument.hasUnsavedChanges }

        let ran = RanMark()
        parent.closeNestedChild(interactive: false) { ran.isSet = true }
        #expect(ran.isSet)
        #expect(parent.nestedNavigation == nil)
        #expect(child.document == nil)
        #expect(!childDocument.hasUnsavedChanges)
        await childDocument.closedByController()
        try await waitFor { !FileManager.default.fileExists(atPath: copy.deletingLastPathComponent().path) }

        try await waitFor { parent.navigationController?.presentedViewController == nil }
        parent.document = nil
        await parentDocument.closedByController()
        window.isHidden = true
        window.rootViewController = nil
    }

    // MARK: - A parent with a nested archive on screen

    /// A parent archive in a window of its own, with `levels` nested archives presented one over the
    /// other (each a copy of `zip/deflate.zip`), all open and on screen.
    private struct Nest {
        let window: UIWindow
        let parent: ArchiveDocumentViewController
        let parentDocument: ArchiveDocument
        /// The nested archives' controllers and documents, the first over `parent`.
        var children: [ArchiveDocumentViewController] = []
        var documents: [ArchiveDocument] = []
        var copies: [URL] = []
    }

    private func makeNest(levels: Int = 1) async throws -> Nest {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let parentDocument = ArchiveDocument(fileURL: try Fixture.copy("zip/deflate.zip"))
        #expect(await parentDocument.openOnMain())
        let parent = ArchiveDocumentViewController(document: nil)
        parent.document = parentDocument
        let window = UIWindow(windowScene: scene)
        window.rootViewController = ArchiveNavigationController(rootViewController: parent)
        window.isHidden = false
        var nest = Nest(window: window, parent: parent, parentDocument: parentDocument)
        try await waitFor { parent.screenState != nil }
        var presenter = parent
        do {
            for level in 0..<levels {
                let copy = try await makeNestedCopy(name: level == 0 ? "inner.zip" : "level\(level + 2).zip")
                nest.copies.append(copy)
                presenter.presentNestedArchive(at: copy)
                let nav = try #require(presenter.nestedNavigation)
                try await waitFor { nav.presentingViewController != nil && !nav.isBeingPresented }
                let child = try #require(presenter.nestedChild)
                let document = try #require(child.document as? ArchiveDocument)
                try await waitFor { document.documentState == .normal && child.screenState?.model != nil }
                nest.children.append(child)
                nest.documents.append(document)
                presenter = child
            }
        } catch {
            try? await tearDown(nest)
            throw error
        }
        return nest
    }

    /// `body` with a nest of `levels` nested archives, torn down after it even when it throws (a failed
    /// `#require`), so no window, controller or document is left for the next serialized test.
    private func withNest(levels: Int = 1, _ body: (inout Nest) async throws -> Void) async throws {
        var nest = try await makeNest(levels: levels)
        do {
            try await body(&nest)
        } catch {
            try? await tearDown(nest)
            throw error
        }
        try await tearDown(nest)
    }

    /// Everything off screen and closed; the copies' folders gone.
    private func tearDown(_ nest: Nest) async throws {
        nest.parent.closeNestedChild(interactive: false)
        try await waitFor { nest.parent.navigationController?.presentedViewController == nil }
        if nest.parent.document != nil {
            nest.parent.document = nil
            await nest.parentDocument.closedByController()
        }
        nest.window.isHidden = true
        nest.window.rootViewController = nil
        for copy in nest.copies {
            try? FileManager.default.removeItem(at: copy.deletingLastPathComponent().deletingLastPathComponent())
        }
    }

    /// Open In (or the iOS 17 browser) closing the parent while the nested archive has a sheet up:
    /// Done's alert can't come up over it, so nothing closes and `then` is dropped; no alert is left pending.
    @Test(.timeLimit(.minutes(1))) func interactiveCloseUnderASheetKeepsBoth() async throws {
        try await withNest { nest in
            let child = nest.children[0]
            try #require(nest.documents[0].session.model).remove(["hello.txt"])
            let state = try #require(child.screenState)
            try await waitFor { state.hasUnsavedEdits }
            let childNav = try #require(child.navigationController)
            let sheet = UIViewController()
            childNav.present(sheet, animated: false)
            try await waitFor { sheet.presentingViewController != nil && !sheet.isBeingPresented }

            let ran = RanMark()
            nest.parent.closeNestedChild(interactive: true) { ran.isSet = true }
            #expect(!ran.isSet)
            #expect(!state.isDoneAlertShown)
            #expect(nest.parent.nestedChild === child)
            #expect(child.document != nil)

            sheet.dismiss(animated: false)
            try await waitFor { childNav.presentedViewController == nil }
        }
    }

    /// A nested archive's own close (Done with nothing unsaved, "Save…" once its copy is saved)
    /// leaves no unsaved changes on its document, and the parent takes the key focus back.
    @Test(.timeLimit(.minutes(1))) func nestedCloseClearsChangesAndRefocusesParent() async throws {
        try await withNest { nest in
            let child = nest.children[0]
            let childDocument = nest.documents[0]
            childDocument.updateChangeCount(.done)
            try await waitFor { childDocument.hasUnsavedChanges }

            child.closeDocument()
            try await waitFor { nest.parent.nestedNavigation == nil }
            #expect(!childDocument.hasUnsavedChanges)
            #expect(nest.parent.navigationController?.isFirstResponder == true)
            await childDocument.closedByController()
        }
    }

    /// A non-interactive close while the nested archive is still coming up: UIKit drops that
    /// dismissal, so it is tried again once the presentation is over.
    @Test(.timeLimit(.minutes(1))) func nonInteractiveCloseDuringPresentStillDismisses() async throws {
        try await withNest(levels: 0) { nest in
            let copy = try await makeNestedCopy()
            nest.copies.append(copy)
            nest.parent.presentNestedArchive(at: copy)
            let nav = try #require(nest.parent.nestedNavigation)
            let childDocument = nest.parent.nestedChild?.document as? ArchiveDocument
            // Still coming up, so the first dismissal is dropped and only the retry takes it away.
            try #require(nav.isBeingPresented)

            nest.parent.closeNestedChild(interactive: false)
            #expect(nest.parent.nestedNavigation == nil)
            try await waitFor { nav.presentingViewController == nil }
            await childDocument?.closedByController()
        }
    }

    /// The parent closing (Back, Open In) with an edited nested archive over it: Done's alert asks
    /// first. Cancel keeps both open; Don't Save closes the nested archive, then the parent.
    @Test(.timeLimit(.minutes(1))) func interactiveParentCloseAsksCancelThenDontSave() async throws {
        try await withNest { nest in
            let child = nest.children[0]
            let childDocument = nest.documents[0]
            try #require(childDocument.session.model).remove(["hello.txt"])
            let state = try #require(child.screenState)
            try await waitFor { state.hasUnsavedEdits }

            nest.parent.closeDocument()
            #expect(state.isDoneAlertShown)
            state.doneAlertCancel()
            try await waitFor { child.navigationController?.presentedViewController == nil }
            #expect(nest.parent.document != nil)
            #expect(nest.parent.nestedChild === child)
            #expect(child.document != nil)

            nest.parent.closeDocument()
            #expect(state.isDoneAlertShown)
            state.doneAlertDiscard()
            try await waitFor { nest.parent.document == nil }
            #expect(nest.parent.nestedNavigation == nil)
            #expect(child.document == nil)
            await childDocument.closedByController()
            await nest.parentDocument.closedByController()
            try await waitFor { !FileManager.default.fileExists(atPath: nest.copies[0].deletingLastPathComponent().path) }
        }
    }

    /// Deepest first: with level3.zip over inner.zip, the parent's close asks the grandchild about its
    /// edits; once it has gone, inner.zip (no edits) closes, then the parent.
    @Test(.timeLimit(.minutes(1))) func interactiveCloseGoesDeepestFirst() async throws {
        try await withNest(levels: 2) { nest in
            let (child, grandchild) = (nest.children[0], nest.children[1])
            #expect(nest.copies[1].lastPathComponent == "level3.zip")
            try #require(nest.documents[1].session.model).remove(["hello.txt"])
            let childState = try #require(child.screenState)
            let grandchildState = try #require(grandchild.screenState)
            try await waitFor { grandchildState.hasUnsavedEdits }

            nest.parent.closeDocument()
            #expect(grandchildState.isDoneAlertShown)
            #expect(!childState.isDoneAlertShown)
            #expect(child.document != nil)

            grandchildState.doneAlertDiscard()
            try await waitFor { nest.parent.document == nil }
            #expect(!childState.isDoneAlertShown)
            #expect(nest.parent.nestedNavigation == nil)
            #expect(child.nestedNavigation == nil)
            #expect(child.document == nil && grandchild.document == nil)
            await nest.documents[1].closedByController()
            await nest.documents[0].closedByController()
            await nest.parentDocument.closedByController()
        }
    }

    /// Done while the nested archive is already closing does nothing more; a parent's close that
    /// arrives then runs once that close has ended, without asking.
    @Test(.timeLimit(.minutes(1))) func closeRequestsDuringAnActiveCloseWaitForIt() async throws {
        try await withNest { nest in
            let child = nest.children[0]
            let state = try #require(child.screenState)

            child.closeDocument()
            #expect(child.isClosing)
            state.requestDone()
            let ran = RanMark()
            nest.parent.closeNestedChild(interactive: true) { ran.isSet = true }
            #expect(!ran.isSet)
            #expect(!state.isDoneAlertShown)

            try await waitFor { ran.isSet }
            #expect(nest.parent.nestedNavigation == nil)
            #expect(child.document == nil)
            await nest.documents[0].closedByController()
        }
    }
}

/// Set by a main-actor callback the test checks after.
@MainActor private final class RanMark { var isSet = false }
