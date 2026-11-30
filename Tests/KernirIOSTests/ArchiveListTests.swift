import Foundation
import Testing
import UIKit
import KernirCore
@testable import Kernir

/// The UIKit archive list (`ArchiveListController`): its snapshots and
/// how its selection maps to the state's.
@MainActor struct ArchiveListTests {
    private static func row(_ path: String, folder: Bool = false, pending: Bool = false,
                            detail: String = "1 KB") -> ArchiveListRow {
        ArchiveListRow(item: ArchiveItem(path: path, name: (path as NSString).lastPathComponent, isDirectory: folder,
                                         size: 1024, kind: "", modificationDate: nil, isPendingAddition: pending,
                                         children: folder ? [] : nil),
                       detail: detail, spokenDetail: detail)
    }

    private static func byPath(_ rows: [ArchiveListRow]) -> [String: ArchiveListRow] {
        Dictionary(uniqueKeysWithValues: rows.map { ($0.path, $0) })
    }

    @Test func firstUpdateListsEveryRowInOrderAndReconfiguresNone() {
        let update = ArchiveListUpdate.between([:], [Self.row("b"), Self.row("a")])
        #expect(update == ArchiveListUpdate(ids: ["b", "a"], reconfigured: []))
    }

    /// A row still listed whose detail or pending mark changed is reconfigured; unchanged rows aren't.
    @Test func changedRowsAreReconfigured() {
        let old = Self.byPath([Self.row("a"), Self.row("b"), Self.row("c")])
        let update = ArchiveListUpdate.between(old, [Self.row("a", detail: "2 KB"), Self.row("c", pending: true),
                                                     Self.row("b"), Self.row("d")])
        #expect(update.ids == ["a", "c", "b", "d"])
        #expect(update.reconfigured == ["a", "c"])
    }

    /// The data source refuses a repeated identifier: the first row with a path is kept.
    @Test func repeatedPathIsListedOnce() {
        #expect(ArchiveListUpdate.between([:], [Self.row("a"), Self.row("a", detail: "x")]).ids == ["a"])
    }

    @Test func entryItemKeepsWhatEntryRowShows() {
        let item = Self.row("docs/x", folder: true, pending: true).entryItem
        #expect(item.path == "docs/x" && item.name == "x" && item.isDirectory && item.isPendingAddition)
    }

    @Test func selectionChangeSelectsAndDeselectsInListOrder() {
        let change = ArchiveListSelectionChange.from(shown: ["a", "c"], wanted: ["c", "d", "b", "gone"],
                                                     isSelecting: true, in: ["a", "b", "c", "d"])
        #expect(change == ArchiveListSelectionChange(select: ["b", "d"], deselect: ["a"]))
    }

    /// Outside Select mode no cell stays selected.
    @Test func noSelectionOutsideSelectMode() {
        let change = ArchiveListSelectionChange.from(shown: ["a"], wanted: ["a", "b"], isSelecting: false,
                                                     in: ["a", "b"])
        #expect(change == ArchiveListSelectionChange(select: [], deselect: ["a"]))
    }

    @Test func emptyStates() {
        #expect(ArchiveListEmptyState.forLevel(rowCount: 2, searchText: "", canEdit: true) == nil)
        #expect(ArchiveListEmptyState.forLevel(rowCount: 0, searchText: "", canEdit: true) == .noItems(offersAdding: true))
        #expect(ArchiveListEmptyState.forLevel(rowCount: 0, searchText: "", canEdit: false) == .noItems(offersAdding: false))
        #expect(ArchiveListEmptyState.forLevel(rowCount: 0, searchText: "zz", canEdit: true) == .noResults("zz"))
    }

    /// State to cells: Select mode edits the collection view and selects the state's rows; cells to state:
    /// a selected or deselected cell changes the state's selection; leaving Select mode clears the cells.
    /// A controller on a state with no archive open, its collection view sized, not in a window.
    private static func makeController() -> (ArchiveListController, ScreenState, UICollectionView) {
        let document = ArchiveDocument(fileURL: URL(fileURLWithPath: "/tmp/archive-list-tests.zip"),
                                       keychainService: "com.kernir.app.tests.\(UUID().uuidString)")
        let state = ScreenState(document: document)
        let controller = ArchiveListController(state: state, path: "")
        controller.loadViewIfNeeded()
        let view = controller.collectionView!
        view.frame = CGRect(x: 0, y: 0, width: 390, height: 800)
        return (controller, state, view)
    }

    /// The row the cell at `item` shows, after a layout pass.
    private static func shownRow(_ view: UICollectionView, at item: Int) -> ArchiveListRow? {
        view.layoutIfNeeded()
        let cell = view.cellForItem(at: IndexPath(item: item, section: 0)) as? ArchiveListCell
        return cell?.row
    }

    /// The data source lists the rows' paths in order; a row whose content changed is shown changed.
    @Test func applyListsRowsAndReconfiguresChangedOnes() throws {
        let (controller, _, view) = Self.makeController()
        controller.apply(rows: [Self.row("a"), Self.row("b")], isSelecting: false,
                         selection: [], canEdit: false, emptyState: nil)
        #expect(controller.listedIDs == ["a", "b"])
        #expect(Self.shownRow(view, at: 1)?.detail == "1 KB")

        controller.apply(rows: [Self.row("b", detail: "2 KB"), Self.row("a"), Self.row("c")], isSelecting: false,
                         selection: [], canEdit: false, emptyState: nil)
        #expect(controller.listedIDs == ["b", "a", "c"])
        #expect(Self.shownRow(view, at: 0) == Self.row("b", detail: "2 KB"))
        #expect(Self.shownRow(view, at: 2) == Self.row("c"))
    }

    /// The same rows again (a selection tap rebuilds the body) leave the snapshot alone.
    @Test func sameRowsKeepTheSnapshot() {
        let (controller, _, _) = Self.makeController()
        let rows = [Self.row("a"), Self.row("b")]
        controller.apply(rows: rows, isSelecting: false, selection: [], canEdit: false, emptyState: nil)
        let applied = controller.snapshotApplyCount
        controller.apply(rows: rows, isSelecting: true, selection: ["a"], canEdit: false, emptyState: nil)
        #expect(controller.snapshotApplyCount == applied)
        controller.apply(rows: rows + [Self.row("c")], isSelecting: true,
                         selection: ["a"], canEdit: false, emptyState: nil)
        #expect(controller.snapshotApplyCount == applied + 1)
    }

    /// Rename in Select mode: the renamed row's new path is listed, and selected as the state's selection
    /// follows it; the old one is gone from the cells' selection.
    @Test func renameInSelectModeSelectsTheNewPath() {
        let (controller, _, view) = Self.makeController()
        controller.apply(rows: [Self.row("a"), Self.row("b")], isSelecting: true,
                         selection: ["a"], canEdit: false, emptyState: nil)
        #expect(view.indexPathsForSelectedItems == [IndexPath(item: 0, section: 0)])
        controller.apply(rows: [Self.row("b"), Self.row("z")], isSelecting: true,
                         selection: ["z"], canEdit: false, emptyState: nil)
        #expect(controller.listedIDs == ["b", "z"])
        #expect(view.indexPathsForSelectedItems == [IndexPath(item: 1, section: 0)])
    }

    /// The archive turning editable with the same rows (the apply skips the diff) still gives the cells
    /// already made VoiceOver's Delete, and turning read-only takes it away.
    @Test func editCapabilityReachesConfiguredCells() throws {
        let (controller, _, view) = Self.makeController()
        let rows = [Self.row("a"), Self.row("b")]
        func shownCell() throws -> ArchiveListCell {
            view.layoutIfNeeded()
            return try #require(view.cellForItem(at: IndexPath(item: 1, section: 0)) as? ArchiveListCell)
        }
        controller.apply(rows: rows, isSelecting: false, selection: [], canEdit: false, emptyState: nil)
        #expect(try !shownCell().canDelete)
        controller.apply(rows: rows, isSelecting: false, selection: [], canEdit: true, emptyState: nil)
        #expect(try shownCell().canDelete)
        controller.apply(rows: rows + [Self.row("c")], isSelecting: false,
                         selection: [], canEdit: true, emptyState: nil)
        #expect(try shownCell().canDelete)
        view.layoutIfNeeded()
        #expect((view.cellForItem(at: IndexPath(item: 2, section: 0)) as? ArchiveListCell)?.canDelete == true)
        controller.apply(rows: rows + [Self.row("c")], isSelecting: false,
                         selection: [], canEdit: false, emptyState: nil)
        #expect(try !shownCell().canDelete)
    }

    /// The empty state sits behind the cells while the level lists nothing, and goes with the first row.
    @Test func emptyStateIsTheBackgroundView() throws {
        let (controller, _, view) = Self.makeController()
        controller.apply(rows: [], isSelecting: false,
                         selection: [], canEdit: false, emptyState: .noItems(offersAdding: true))
        let empty = try #require(view.backgroundView as? UIContentUnavailableView)
        #expect(!empty.isUserInteractionEnabled)
        let noItems = try #require(empty.configuration as? UIContentUnavailableConfiguration)
        #expect(noItems.image != nil && noItems.text != nil && noItems.secondaryText != nil)
        controller.apply(rows: [], isSelecting: false,
                         selection: [], canEdit: false, emptyState: .noItems(offersAdding: true))
        #expect(view.backgroundView === empty)
        controller.apply(rows: [], isSelecting: false, selection: [], canEdit: false, emptyState: .noItems(offersAdding: false))
        let readOnly = try #require((view.backgroundView as? UIContentUnavailableView)?.configuration
            as? UIContentUnavailableConfiguration)
        #expect(readOnly.text != nil && readOnly.secondaryText == nil)
        controller.apply(rows: [], isSelecting: false, selection: [], canEdit: false, emptyState: .noResults("zz"))
        let noResults = try #require((view.backgroundView as? UIContentUnavailableView)?.configuration
            as? UIContentUnavailableConfiguration)
        #expect(noResults.text?.hasPrefix("No Results") == true)
        controller.apply(rows: [Self.row("a")], isSelecting: false, selection: [], canEdit: false, emptyState: nil)
        #expect(view.backgroundView == nil)
    }

    /// The row cache makes rows again when the model's items, the search, the order or the model change;
    /// otherwise it hands out the rows it has.
    @Test func rowCacheFollowsRevisionSearchOrderAndModel() {
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        let model = ArchiveModel(reader: FakeReader(entries: SampleArchive().entries), undoManager: undoManager)
        let cache = ArchiveListRowCache()
        var made = 0
        func rows(_ model: ArchiveModel, search: String = "", order: FolderSortOrder = .default) -> [ArchiveListRow] {
            cache.rows(model.children(of: "", matching: search), of: model, path: "", searchText: search,
                       order: order) { made += 1; return ArchiveListRow(item: $0, detail: "", spokenDetail: "") }
        }
        let first = rows(model)
        let count = first.count
        #expect(count > 1 && made == count)
        #expect(rows(model) == first && made == count)
        _ = rows(model, search: "src")
        #expect(made > count)
        made = 0
        _ = rows(model, search: "src")
        #expect(made == 0)
        _ = rows(model, search: "src", order: FolderSortOrder(key: .name, ascending: false))
        #expect(made > 0)
        made = 0
        undoManager.beginUndoGrouping()
        model.remove(["README.md"])
        undoManager.endUndoGrouping()
        #expect(!rows(model, search: "src", order: FolderSortOrder(key: .name, ascending: false)).isEmpty)
        #expect(made > 0)
        made = 0
        let other = ArchiveModel(reader: FakeReader(entries: SampleArchive().entries), undoManager: nil)
        _ = rows(other, search: "src", order: FolderSortOrder(key: .name, ascending: false))
        #expect(made > 0)
    }

    @Test func selectionFollowsBothWays() {
        let (controller, state, view) = Self.makeController()
        state.isSelecting = true
        state.selection = ["b"]
        let rows = [Self.row("a"), Self.row("b"), Self.row("c")]
        controller.apply(rows: rows, isSelecting: true, selection: ["b"], canEdit: false, emptyState: nil)
        #expect(view.isEditing)
        #expect(view.indexPathsForSelectedItems == [IndexPath(item: 1, section: 0)])

        view.selectItem(at: IndexPath(item: 2, section: 0), animated: false, scrollPosition: [])
        controller.collectionView(view, didSelectItemAt: IndexPath(item: 2, section: 0))
        #expect(state.selection == ["b", "c"])
        controller.collectionView(view, didDeselectItemAt: IndexPath(item: 2, section: 0))
        #expect(state.selection == ["b"])

        controller.apply(rows: rows, isSelecting: false, selection: [], canEdit: false, emptyState: nil)
        #expect(!view.isEditing)
        #expect((view.indexPathsForSelectedItems ?? []).isEmpty)
        #expect(!controller.collectionView(view, shouldSelectItemAt: IndexPath(item: 0, section: 0)))
    }

    /// ⌘Z and the system's undo reach the document's undo manager from the list too, should a cell or the
    /// collection view hold the key focus (the level's hosting view in between has an undo manager of its own).
    @Test func undoReachesTheDocumentFromTheList() throws {
        let (controller, state, view) = Self.makeController()
        let undo = try #require(state.responderUndoManager)
        #expect(controller.undoManager === undo)
        #expect(view.undoManager === undo)
    }
}
