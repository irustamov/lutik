import SwiftUI
import UIKit
import UniformTypeIdentifiers

// The UIKit list's drag and drop, on the state's half in ArchiveDragDrop.swift. A row drags out through `ScreenState.dragProvider`; in Select mode a selected
// row drags the whole selection. A drop over a folder row goes into that folder (the cell shows it is the
// target), anywhere else into the level on screen, through the same gates: this archive's own rows move
// (`performMoveDrop`), anything else is added the way ＋ adds it (`acceptDrop`). Folder rows spring-load:
// a drag held over one opens it.
extension ArchiveListController: UICollectionViewDragDelegate, UICollectionViewDropDelegate {
    /// Turns on the collection view's drag (off by default on the iPhone), drop and spring loading.
    func enableDragAndDrop() {
        collectionView.dragDelegate = self
        collectionView.dropDelegate = self
        collectionView.dragInteractionEnabled = true
        collectionView.isSpringLoaded = true
    }

    // MARK: - Drag

    /// The row at `indexPath`, or in Select mode the selection in list order when the row is selected;
    /// less the rows a drag `carries` already, so none of them gets a second marker.
    func dragItems(at indexPath: IndexPath, carrying carried: Set<String> = []) -> [UIDragItem] {
        guard let id = rowID(at: indexPath) else { return [] }
        let paths = collectionView.isEditing && state.selection.contains(id)
            ? ids.filter { state.selection.contains($0) } : [id]
        return paths.compactMap { path in
            guard !carried.contains(path), state.model?.item(at: path) != nil else { return nil }
            let item = UIDragItem(itemProvider: state.dragProvider(for: path))
            item.localObject = path
            return item
        }
    }

    /// This document's rows a drag carried are forgotten once it ends, dropped anywhere or not.
    func forgetDrag(_ items: [UIDragItem]) {
        state.forgetDraggedRows(items.map(\.itemProvider))
    }

    func collectionView(_ collectionView: UICollectionView, itemsForBeginning session: UIDragSession,
                        at indexPath: IndexPath) -> [UIDragItem] {
        dragItems(at: indexPath)
    }

    /// A tap on another row during a drag adds it, unless the drag carries it already.
    func collectionView(_ collectionView: UICollectionView, itemsForAddingTo session: UIDragSession,
                        at indexPath: IndexPath, point: CGPoint) -> [UIDragItem] {
        dragItems(at: indexPath, carrying: Set(session.items.compactMap { $0.localObject as? String }))
    }

    func collectionView(_ collectionView: UICollectionView, dragSessionDidEnd session: UIDragSession) {
        forgetDrag(session.items)
    }

    // MARK: - Drop

    /// Where a drop at `point` goes: a folder row's own folder (`row`), else the level on screen.
    private func dropTarget(at point: CGPoint) -> (directory: String, folderRow: String?) {
        guard let indexPath = collectionView.indexPathForItem(at: point), let id = rowID(at: indexPath),
              let item = state.model?.item(at: id) else { return (path, nil) }
        return (state.dropDirectory(forRow: item, in: path), item.isDirectory ? id : nil)
    }

    /// The proposal for `providers` hovering at `point` (`ScreenState.dropProposal(hovering:conforms:into:)`):
    /// into a folder row it takes them, else level. Remembers whether a folder row takes it, for spring loading.
    func dropProposal(at point: CGPoint, providers: [NSItemProvider],
                      conforms: ([UTType]) -> Bool) -> UICollectionViewDropProposal {
        let target = dropTarget(at: point)
        let operation: UIDropOperation = switch state.dropProposal(hovering: providers, conforms: conforms,
                                                                   into: target.directory).operation {
        case .copy: .copy
        case .move: .move
        case .forbidden: .forbidden
        default: .cancel
        }
        let isTaken = operation == .copy || operation == .move
        hoveredDrop = target.folderRow.map { ($0, isTaken) }
        guard target.folderRow != nil, isTaken else { return UICollectionViewDropProposal(operation: operation) }
        return UICollectionViewDropProposal(operation: operation, intent: .insertIntoDestinationIndexPath)
    }

    /// Drops `providers` at `point`: this archive's own rows move, anything else is added. False when refused.
    func performDrop(_ providers: [NSItemProvider], at point: CGPoint) -> Bool {
        let directory = dropTarget(at: point).directory
        if state.performMoveDrop(providers, into: directory) { return true }
        return state.acceptDrop(providers, to: directory)
    }

    func collectionView(_ collectionView: UICollectionView, dropSessionDidUpdate session: UIDropSession,
                        withDestinationIndexPath destinationIndexPath: IndexPath?) -> UICollectionViewDropProposal {
        dropProposal(at: session.location(in: collectionView), providers: session.items.map(\.itemProvider)) {
            session.hasItemsConforming(toTypeIdentifiers: $0.map(\.identifier))
        }
    }

    func collectionView(_ collectionView: UICollectionView, performDropWith coordinator: UICollectionViewDropCoordinator) {
        hoveredDrop = nil
        _ = performDrop(coordinator.items.map(\.dragItem.itemProvider),
                        at: coordinator.session.location(in: collectionView))
    }

    func collectionView(_ collectionView: UICollectionView, dropSessionDidExit session: UIDropSession) {
        hoveredDrop = nil
    }

    func collectionView(_ collectionView: UICollectionView, dropSessionDidEnd session: UIDropSession) {
        hoveredDrop = nil
    }

    // MARK: - Spring loading

    /// A folder row opens under a held drag when the drop over it isn't refused; never in Select mode.
    func springLoads(at indexPath: IndexPath) -> Bool {
        guard !collectionView.isEditing, let id = rowID(at: indexPath),
              state.model?.item(at: id)?.isDirectory == true, let hoveredDrop else { return false }
        return hoveredDrop.row == id && hoveredDrop.isTaken
    }

    func collectionView(_ collectionView: UICollectionView, shouldSpringLoadItemAt indexPath: IndexPath,
                        with context: UISpringLoadedInteractionContext) -> Bool {
        springLoads(at: indexPath)
    }

    /// Opens the folder a held drag sprang; once, should UIKit report it both as a selection and as the
    /// primary action in the same turn.
    func springOpen(_ id: String) {
        guard springOpening != id else { return }
        springOpening = id
        Task { @MainActor [weak self] in self?.springOpening = nil }
        let state = state
        Task { await state.open(id) }
    }
}
