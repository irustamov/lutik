import Foundation
import Testing
import UIKit
import UniformTypeIdentifiers
import KernirCore
@testable import Kernir

/// The UIKit list's drag and drop (`ArchiveListController+DragDrop`): a row (or Select mode's selection)
/// drags out through `ScreenState.dragProvider`; a drop on a folder row goes into that folder, anywhere
/// else into the level on screen, through the state's gates (`dropProposal`, `performMoveDrop`, `acceptDrop`);
/// folder rows spring-load. In `ScreenStateTests` for its `.serialized`: `ArchiveDocument.engine` is a
/// process-wide test seam.
extension ScreenStateTests {
    /// Opens a copy of a ZIP fixture with a fake engine listing `SampleArchive`'s entries (or `entries`).
    private func openForListDrop(entries: [ArchiveEntry] = SampleArchive().entries) async throws -> ScreenState {
        let url = try Fixture.copy("zip/deflate.zip")
        ArchiveDocument.engine = FakeEngine(reader: { url in
            FakeReader(entries: entries, format: .zip, url: url)
        }).engine
        defer { ArchiveDocument.engine = .live }
        let document = ArchiveDocument(fileURL: url)
        #expect(await document.openOnMain())
        #expect(document.session.model != nil)
        return ScreenState(document: document)
    }

    /// A laid-out controller on the top level listing src, README.md and brief.pdf, and each row's center.
    private func listForDrop(_ state: ScreenState) throws -> (ArchiveListController, UICollectionView, [String: CGPoint]) {
        let model = try #require(state.model)
        let controller = ArchiveListController(state: state, path: "")
        controller.loadViewIfNeeded()
        let view = try #require(controller.collectionView)
        view.frame = CGRect(x: 0, y: 0, width: 390, height: 800)
        let paths = ["src", "README.md", "brief.pdf"]
        let rows = try paths.map { path in
            ArchiveListRow(item: try #require(model.item(at: path)), detail: "", spokenDetail: "")
        }
        controller.apply(rows: rows, isSelecting: false, selection: [], canEdit: state.canEdit, emptyState: nil)
        view.layoutIfNeeded()
        var centers: [String: CGPoint] = [:]
        for (index, path) in paths.enumerated() {
            let frame = try #require(view.layoutAttributesForItem(at: IndexPath(item: index, section: 0))).frame
            centers[path] = CGPoint(x: frame.midX, y: frame.midY)
        }
        return (controller, view, centers)
    }

    /// The calls that reach the model's move.
    @MainActor private final class ListMoveRecorder {
        var calls: [(paths: [String], folder: String)] = []

        func install(on state: ScreenState) {
            state.moveOperations.move = { [self] _, paths, folder in
                calls.append((paths, folder))
                return .success(Dictionary(uniqueKeysWithValues: paths.map { path in
                    let name = (path as NSString).lastPathComponent
                    return (path, folder.isEmpty ? name : folder + "/" + name)
                }))
            }
        }
    }

    /// A file from another app: a named plain-text file representation.
    private func foreignFile() -> NSItemProvider {
        let provider = NSItemProvider()
        provider.suggestedName = "notes.txt"
        provider.registerFileRepresentation(forTypeIdentifier: UTType.plainText.identifier, fileOptions: [],
                                            visibility: .all) { _ in nil }
        return provider
    }

    private func noConformance(_ types: [UTType]) -> Bool { false }

    /// Rows drag on the iPhone too and folders spring-load. A row drags itself, with its path as the local
    /// object and this document's markers; in Select mode a selected row drags the whole selection in list order.
    @Test func listControllerDragsTheRowOrTheSelection() async throws {
        let state = try await openForListDrop()
        let (controller, view, _) = try listForDrop(state)
        #expect(view.dragInteractionEnabled)
        #expect(view.isSpringLoaded)
        #expect(view.dragDelegate === controller && view.dropDelegate === controller)

        let one = controller.dragItems(at: IndexPath(item: 1, section: 0))
        #expect(one.map { $0.localObject as? String } == ["README.md"])
        #expect(state.draggedPaths(one.map(\.itemProvider)) == ["README.md"])

        state.isSelecting = true
        state.selection = ["brief.pdf", "src"]
        let rows = try ["src", "README.md", "brief.pdf"].map { path in
            ArchiveListRow(item: try #require(state.model?.item(at: path)), detail: "", spokenDetail: "")
        }
        controller.apply(rows: rows, isSelecting: true, selection: state.selection, canEdit: state.canEdit,
                         emptyState: nil)
        let selected = controller.dragItems(at: IndexPath(item: 2, section: 0))
        #expect(selected.map { $0.localObject as? String } == ["src", "brief.pdf"])
        let unselected = controller.dragItems(at: IndexPath(item: 1, section: 0))
        #expect(unselected.map { $0.localObject as? String } == ["README.md"])
        await state.document.closeOnMain()
    }

    /// Over a folder row a drop it takes goes into that folder; over a file row or below the rows, into the
    /// level. This archive's own rows move only where they are not already, never into themselves.
    @Test func listControllerProposesDropsByTarget() async throws {
        let state = try await openForListDrop()
        let (controller, _, centers) = try listForDrop(state)
        let below = CGPoint(x: 195, y: 700)
        let readme = [state.dragProvider(for: "README.md")]

        let intoSrc = controller.dropProposal(at: try #require(centers["src"]), providers: readme,
                                              conforms: noConformance)
        #expect(intoSrc.operation == .move && intoSrc.intent == .insertIntoDestinationIndexPath)
        let onFile = controller.dropProposal(at: try #require(centers["brief.pdf"]), providers: readme,
                                             conforms: noConformance)
        #expect(onFile.operation == .forbidden && onFile.intent == .unspecified, "README.md is already here")
        #expect(controller.dropProposal(at: below, providers: readme, conforms: noConformance).operation == .forbidden)
        let srcOnItself = controller.dropProposal(at: try #require(centers["src"]),
                                                  providers: [state.dragProvider(for: "src")], conforms: noConformance)
        #expect(srcOnItself.operation == .forbidden && srcOnItself.intent == .unspecified)

        let foreignIntoSrc = controller.dropProposal(at: try #require(centers["src"]), providers: [foreignFile()],
                                                     conforms: noConformance)
        #expect(foreignIntoSrc.operation == .copy && foreignIntoSrc.intent == .insertIntoDestinationIndexPath)
        let foreignBelow = controller.dropProposal(at: below, providers: [foreignFile()], conforms: noConformance)
        #expect(foreignBelow.operation == .copy && foreignBelow.intent == .unspecified)
        await state.document.closeOnMain()
    }

    /// A row dropped onto a folder row moves into it, and the drag is forgotten; dropped where it already
    /// is, nothing moves.
    @Test func listControllerDropOntoFolderRowMovesIntoIt() async throws {
        let state = try await openForListDrop()
        let recorder = ListMoveRecorder()
        recorder.install(on: state)
        let (controller, _, centers) = try listForDrop(state)

        let stays = [state.dragProvider(for: "README.md")]
        #expect(!controller.performDrop(stays, at: CGPoint(x: 195, y: 700)))
        #expect(recorder.calls.isEmpty)

        let dropped = [state.dragProvider(for: "README.md")]
        #expect(controller.performDrop(dropped, at: try #require(centers["src"])))
        #expect(recorder.calls.map(\.paths) == [["README.md"]])
        #expect(recorder.calls.map(\.folder) == ["src"])
        #expect(state.draggedPaths(dropped) == nil, "a drop forgets its drag")
        await state.document.closeOnMain()
    }

    /// An empty level (no rows, its empty state shown) takes a drop anywhere on it: this archive's own row
    /// moves into it, a file from another app is copied in.
    @Test func listControllerDropIntoEmptyLevel() async throws {
        let empty = ArchiveEntry(path: "empty", isDirectory: true, size: nil, compressedSize: nil,
                                 modificationDate: Date())
        let state = try await openForListDrop(entries: SampleArchive().entries + [empty])
        let recorder = ListMoveRecorder()
        recorder.install(on: state)
        let controller = ArchiveListController(state: state, path: "empty")
        controller.loadViewIfNeeded()
        let view = try #require(controller.collectionView)
        view.frame = CGRect(x: 0, y: 0, width: 390, height: 800)
        controller.apply(rows: [], isSelecting: false, selection: [], canEdit: state.canEdit,
                         emptyState: .forLevel(rowCount: 0, searchText: "", canEdit: state.canEdit))
        view.layoutIfNeeded()
        #expect(view.backgroundView is UIContentUnavailableView, "the empty state shows")
        let middle = CGPoint(x: 195, y: 400)

        let readme = [state.dragProvider(for: "README.md")]
        let moves = controller.dropProposal(at: middle, providers: readme, conforms: noConformance)
        #expect(moves.operation == .move && moves.intent == .unspecified)
        let copies = controller.dropProposal(at: middle, providers: [foreignFile()], conforms: noConformance)
        #expect(copies.operation == .copy && copies.intent == .unspecified)

        #expect(controller.performDrop(readme, at: middle))
        #expect(recorder.calls.map(\.paths) == [["README.md"]])
        #expect(recorder.calls.map(\.folder) == ["empty"])
        await state.document.closeOnMain()
    }

    /// A folder row spring-loads while the drop over it isn't refused; a file row never, nor in Select mode.
    /// A drag that ends forgets its rows.
    @Test func listControllerSpringLoadsFoldersAndForgetsEndedDrags() async throws {
        let state = try await openForListDrop()
        let (controller, view, centers) = try listForDrop(state)
        let src = IndexPath(item: 0, section: 0)

        _ = controller.dropProposal(at: try #require(centers["src"]), providers: [state.dragProvider(for: "src")],
                                    conforms: noConformance)
        #expect(!controller.springLoads(at: src), "src can't take itself")
        _ = controller.dropProposal(at: try #require(centers["src"]), providers: [state.dragProvider(for: "README.md")],
                                    conforms: noConformance)
        #expect(controller.springLoads(at: src))
        #expect(!controller.springLoads(at: IndexPath(item: 1, section: 0)))
        view.isEditing = true
        #expect(!controller.springLoads(at: src))
        view.isEditing = false

        let items = controller.dragItems(at: IndexPath(item: 1, section: 0))
        #expect(state.draggedPaths(items.map(\.itemProvider)) == ["README.md"])
        controller.forgetDrag(items)
        #expect(state.draggedPaths(items.map(\.itemProvider)) == nil)
        await state.document.closeOnMain()
    }

    /// A row added to a drag leaves out the rows it carries already, before any marker is made for them.
    @Test func listControllerAddsOnlyRowsTheDragDoesNotCarry() async throws {
        let state = try await openForListDrop()
        let (controller, _, _) = try listForDrop(state)
        state.isSelecting = true
        state.selection = ["brief.pdf", "src"]
        let rows = try ["src", "README.md", "brief.pdf"].map { path in
            ArchiveListRow(item: try #require(state.model?.item(at: path)), detail: "", spokenDetail: "")
        }
        controller.apply(rows: rows, isSelecting: true, selection: state.selection, canEdit: state.canEdit,
                         emptyState: nil)
        let markers = state.draggedRowOrder.count
        let added = controller.dragItems(at: IndexPath(item: 2, section: 0), carrying: ["src"])
        #expect(added.map { $0.localObject as? String } == ["brief.pdf"])
        #expect(state.draggedRowOrder.count == markers + 1, "no marker for the carried src")
        #expect(controller.dragItems(at: IndexPath(item: 2, section: 0), carrying: ["src", "brief.pdf"]).isEmpty)
        #expect(state.draggedRowOrder.count == markers + 1)
        await state.document.closeOnMain()
    }

    /// Spring loading reports a folder both as a selection and as the primary action: it opens once
    /// that turn, and again on a later spring.
    @Test func listControllerSpringOpensOncePerTurn() async throws {
        let state = try await openForListDrop()
        let (controller, _, _) = try listForDrop(state)
        var opened: [String] = []
        state.openFolder = { opened.append($0) }
        controller.springOpen("src")
        controller.springOpen("src")
        for _ in 0..<100 { await Task.yield() }
        #expect(opened == ["src"])
        controller.springOpen("src")
        for _ in 0..<100 where opened.count < 2 { await Task.yield() }
        #expect(opened == ["src", "src"])
        await state.document.closeOnMain()
    }
}
