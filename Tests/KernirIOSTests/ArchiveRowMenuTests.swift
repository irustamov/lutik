import Foundation
import Testing
import UIKit
import KernirCore
@testable import Kernir

/// The UIKit list's row context menu (`ArchiveRowMenu`, from `ArchiveListController`) and its long press
/// on empty space: its items, gates and calls, on an open archive.
/// In `ScreenStateTests` for its `.serialized`: `ArchiveDocument.engine` is a process-wide test seam.
extension ScreenStateTests {
    /// Opens a copy of a ZIP fixture with a fake engine listing `SampleArchive`'s entries (`format` as given).
    private func openForRowMenu(format: ArchiveFormat = .zip) async throws -> ScreenState {
        let url = try Fixture.copy("zip/deflate.zip")
        ArchiveDocument.engine = FakeEngine(reader: { url in
            FakeReader(entries: SampleArchive().entries, format: format, url: url)
        }).engine
        defer { ArchiveDocument.engine = .live }
        let document = ArchiveDocument(fileURL: url)
        #expect(await document.openOnMain())
        #expect(document.session.model != nil)
        return ScreenState(document: document)
    }

    private func rowMenu(_ path: String, of state: ScreenState,
                         extractTo: @escaping @MainActor ([String]) -> Void = { _ in }) throws -> ArchiveRowMenu {
        let item = try #require(state.model?.item(at: path))
        return ArchiveRowMenu(item: item, state: state, extractTo: extractTo)
    }

    /// Extract To…'s calls.
    @MainActor private final class ExtractRecorder {
        var calls: [[String]] = []
    }

    private func titles(_ menu: ArchiveRowMenu) -> [[String]] {
        menu.groups.map { $0.map(\.title) }
    }

    private func item(_ title: String, in menu: ArchiveRowMenu) throws -> ArchiveRowMenu.Item {
        try #require(menu.groups.joined().first { $0.title == title })
    }

    /// A file row: Preview and the presenting items, then the edits after a divider, Delete destructive.
    @Test func rowMenuListsAFilesItemsThenItsEdits() async throws {
        let state = try await openForRowMenu()
        let menu = try rowMenu("README.md", of: state)
        #expect(titles(menu) == [["Preview", "Extract Here", "Extract To…", "Share", "Copy"],
                                 ["Rename", "Move…", "Cut", "Delete"]])
        #expect(menu.groups[1].map(\.isDestructive) == [false, false, false, true])
        for title in ["Preview", "Share", "Rename", "Delete"] {
            #expect(try !item(title, in: menu).isDisabled, "\(title)")
        }
        let uiMenu = menu.menu
        #expect(uiMenu.children.count == 6)
        let edits = try #require(uiMenu.children.last as? UIMenu)
        #expect(edits.options.contains(.displayInline))
        let delete = try #require(edits.children.last as? UIAction)
        #expect(delete.title == "Delete" && delete.attributes.contains(.destructive))
    }

    /// A folder row has no Preview; a read-only archive has no edits.
    @Test func rowMenuGatesByKindAndEditability() async throws {
        let state = try await openForRowMenu()
        #expect(titles(try rowMenu("src", of: state)).first == ["Extract Here", "Extract To…", "Share", "Copy"])
        let readOnly = try await openForRowMenu(format: .rar)
        #expect(!readOnly.canEdit)
        #expect(titles(try rowMenu("README.md", of: readOnly)) == [["Preview", "Extract Here", "Extract To…",
                                                                    "Share", "Copy"]])
    }

    /// The items make the state's calls: Extract To… asks for the folder, Rename starts the rename,
    /// Delete removes the row.
    @Test func rowMenuItemsMakeTheListsCalls() async throws {
        let state = try await openForRowMenu()
        let extracted = ExtractRecorder()
        let menu = try rowMenu("README.md", of: state) { extracted.calls.append($0) }
        try item("Extract To…", in: menu).action()
        #expect(extracted.calls == [["README.md"]])
        try item("Rename", in: menu).action()
        #expect(state.renameRequest?.path == "README.md")
        state.renameRequest = nil
        try item("Delete", in: menu).action()
        #expect(state.model?.item(at: "README.md") == nil)
    }

    /// The controller builds the pressed row's menu, with its Extract To…; none for empty space. A long
    /// press begins the empty-space menu only off the rows.
    @Test func listControllerMenusTheRowAndOnlyEmptySpaceLongPresses() async throws {
        let state = try await openForRowMenu()
        let model = try #require(state.model)
        let controller = ArchiveListController(state: state, path: "")
        let extracted = ExtractRecorder()
        controller.extractTo = { extracted.calls.append($0) }
        controller.loadViewIfNeeded()
        let view = try #require(controller.collectionView)
        view.frame = CGRect(x: 0, y: 0, width: 390, height: 800)
        let rows = try ["README.md", "brief.pdf"].map { path in
            ArchiveListRow(item: try #require(model.item(at: path)), detail: "", spokenDetail: "")
        }
        controller.apply(rows: rows, isSelecting: false, selection: [], canEdit: state.canEdit, emptyState: nil)
        view.layoutIfNeeded()
        let first = try #require(view.layoutAttributesForItem(at: IndexPath(item: 0, section: 0))).frame
        let onRow = CGPoint(x: first.midX, y: first.midY)
        let below = CGPoint(x: first.midX, y: 700)

        #expect(controller.collectionView(view, contextMenuConfigurationForItemsAt: [], point: below) == nil)
        #expect(controller.collectionView(view, contextMenuConfigurationForItemsAt: [IndexPath(item: 0, section: 0)],
                                          point: onRow) != nil)
        let menu = try #require(controller.rowMenu(for: "README.md"))
        try item("Extract To…", in: menu).action()
        #expect(extracted.calls == [["README.md"]])
        #expect(controller.rowMenu(for: "missing") == nil)

        #expect(!controller.beginsEmptySpaceMenu(at: onRow))
        #expect(controller.beginsEmptySpaceMenu(at: below))

        let foreign = UILongPressGestureRecognizer()
        view.addGestureRecognizer(foreign)
        #expect(controller.gestureRecognizerShouldBegin(foreign), "only the empty-space press is gated")
        view.removeGestureRecognizer(foreign)
    }

    /// The controller over README.md and brief.pdf in a new window (hidden by the caller); with
    /// `selection`, in Select mode with those rows selected.
    private func listInWindow(_ state: ScreenState, selection: Set<String> = [])
        throws -> (ArchiveListController, UICollectionView, UIWindow) {
        let model = try #require(state.model)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let controller = ArchiveListController(state: state, path: "")
        let window = UIWindow(windowScene: scene)
        window.rootViewController = controller
        window.isHidden = false
        let view = try #require(controller.collectionView)
        let rows = try ["README.md", "brief.pdf"].map { path in
            ArchiveListRow(item: try #require(model.item(at: path)), detail: "", spokenDetail: "")
        }
        state.isSelecting = !selection.isEmpty
        state.selection = selection
        controller.apply(rows: rows, isSelecting: !selection.isEmpty, selection: selection, canEdit: state.canEdit,
                         emptyState: nil)
        view.layoutIfNeeded()
        return (controller, view, window)
    }

    private func waitFor(_ condition: () -> Bool) async throws -> Bool {
        for _ in 0..<500 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    /// A row's share waits for a sheet going away and comes up after it; one that something else stays
    /// over is dropped, as nothing would bring it back.
    @Test func listControllerShareWaitsForADismissalElseDrops() async throws {
        let state = try await openForRowMenu()
        let (controller, _, window) = try listInWindow(state)
        defer { window.isHidden = true }

        let blocker = UIViewController()
        controller.present(blocker, animated: false)
        #expect(try await waitFor { controller.presentedViewController === blocker && blocker.transitionCoordinator == nil },
                "the other sheet settles")
        let dropped = ShareRequest(urls: [], anchor: .row("README.md"))
        state.shareRequest = dropped
        controller.applyShare(dropped)
        #expect(state.shareRequest == nil, "a sheet that stays up drops the share")
        #expect(controller.presentedViewController === blocker)

        blocker.dismiss(animated: true)
        let waiting = ShareRequest(urls: [], anchor: .row("README.md"))
        state.shareRequest = waiting
        controller.applyShare(waiting)
        #expect(state.shareRequest?.id == waiting.id, "a sheet going away holds the share")
        #expect(try await waitFor { controller.presentedViewController is UIActivityViewController },
                "the share comes up once the sheet has gone")
        controller.dismiss(animated: false)
        controller.applyShare(nil)
        await state.document.closeOnMain()
    }

    /// In Select mode a press on a selected row lifts that row alone, as its menu acts on it only.
    @Test func listControllerPreviewsOnlyThePressedRow() async throws {
        let state = try await openForRowMenu()
        let (controller, view, window) = try listInWindow(state, selection: ["README.md", "brief.pdf"])
        defer { window.isHidden = true }
        let readme = IndexPath(item: 0, section: 0)
        let pdf = IndexPath(item: 1, section: 0)
        let frame = try #require(view.layoutAttributesForItem(at: readme)).frame
        let configuration = try #require(controller.collectionView(view, contextMenuConfigurationForItemsAt: [readme, pdf],
                                                                   point: CGPoint(x: frame.midX, y: frame.midY)))
        #expect(configuration.identifier as? String == "README.md")
        let lifted = controller.collectionView(view, contextMenuConfiguration: configuration,
                                               highlightPreviewForItemAt: readme)
        #expect(lifted?.view === view.cellForItem(at: readme))
        #expect(controller.collectionView(view, contextMenuConfiguration: configuration,
                                          highlightPreviewForItemAt: pdf) == nil)
        #expect(controller.collectionView(view, contextMenuConfiguration: configuration,
                                          dismissalPreviewForItemAt: pdf) == nil)

        // Through the collection view's own interaction, as UIKit asks it: no other row in the stack.
        let interaction = try #require(view.interactions.compactMap { $0 as? UIContextMenuInteraction }.first)
        let delegate = try #require(interaction.delegate)
        let asked = try #require(delegate.contextMenuInteraction(interaction,
                                                                 configurationForMenuAtLocation: CGPoint(x: frame.midX, y: frame.midY)))
        let secondaries = asked.secondaryItemIdentifiers.compactMap { ($0.base as AnyObject) as? NSCopying }
        let secondaryPreviews = secondaries.map {
            delegate.contextMenuInteraction?(interaction, configuration: asked, highlightPreviewForItemWithIdentifier: $0)
        }
        #expect(secondaryPreviews.allSatisfy { $0 == nil }, "secondaries \(secondaries)")
        await state.document.closeOnMain()
    }
}
