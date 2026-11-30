import SwiftUI
import UIKit

/// A folder level's rows on a stock `UICollectionView` with a list layout (`ArchiveListView`). Each
/// cell hosts `EntryRow` as one Button element identified by the row's path, as the `List`'s Button
/// rows were. A tap opens the row (`ScreenState.open`); in Select mode it selects instead, and the
/// cells' selection and the state's follow each other. A row's long press shows its context menu
/// (`ArchiveRowMenu`); one on empty space shows ＋'s Paste in the edit menu (`ArchiveEmptySpaceMenu`).
@MainActor final class ArchiveListController: UIViewController, UICollectionViewDelegate,
    UIGestureRecognizerDelegate {
    let state: ScreenState
    let path: String
    private(set) var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<Int, String>!
    private var rows: [String: ArchiveListRow] = [:]
    /// The rows last applied, as given: the same rows again change no cells.
    private var appliedRows: [ArchiveListRow] = []
    /// The listed paths, in order.
    private(set) var ids: [String] = []
    /// Snapshots applied so far (tests).
    private(set) var snapshotApplyCount = 0
    private var emptyState: ArchiveListEmptyState?
    /// The archive takes edits (`ScreenState.canEdit`), as last applied: the cells offer VoiceOver's Delete.
    private var canEdit = false
    /// Set while `apply` changes the cells, so the delegate calls that causes change no state.
    private var isApplying = false
    /// A row menu's Extract To…: `FolderScreen`'s folder question.
    var extractTo: @MainActor ([String]) -> Void = { _ in }
    /// The share request last applied (`ScreenState.shareRequest`), and the one whose sheet is up.
    private var shareRequest: ShareRequest?
    private var presentedShare: (id: UUID, controller: UIActivityViewController)?
    /// The empty-space menu's anchor: a clear view over the visible area that takes no touch.
    private let editMenuAnchor = ArchiveEditMenuAnchor()
    private var editMenuView: ArchiveEditMenuAnchorView!
    /// The long press that brings the empty-space menu up (`beginsEmptySpaceMenu`).
    private weak var emptySpacePress: UILongPressGestureRecognizer?
    /// The folder row a drop hovers over and whether it takes the drop, for spring loading (+DragDrop).
    var hoveredDrop: (row: String, isTaken: Bool)?
    /// The folder a held drag just sprang open, until the next turn (`springOpen`).
    var springOpening: String?

    init(state: ScreenState, path: String) {
        self.state = state
        self.path = path
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func loadView() {
        var configuration = UICollectionLayoutListConfiguration(appearance: .insetGrouped)
        configuration.trailingSwipeActionsConfigurationProvider = { [weak self] indexPath in
            self?.swipeActions(at: indexPath)
        }
        let collectionView = UICollectionView(frame: .zero,
                                              collectionViewLayout: UICollectionViewCompositionalLayout.list(using: configuration))
        collectionView.contentInsetAdjustmentBehavior = .automatic
        collectionView.allowsMultipleSelectionDuringEditing = true
        collectionView.selectionFollowsFocus = false
        collectionView.delegate = self
        let registration = UICollectionView.CellRegistration<ArchiveListCell, String> { [weak self] cell, _, id in
            guard let self, let row = rows[id] else { return }
            cell.accessories = [.multiselect(displayed: .whenEditing)]
            cell.canDelete = canEdit
            cell.delete = { [weak self] in _ = self?.deleteRow(id) }
            cell.row = row
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { view, indexPath, id in
            view.dequeueConfiguredReusableCell(using: registration, for: indexPath, item: id)
        }
        self.collectionView = collectionView
        view = collectionView

        let anchorView = ArchiveEditMenuAnchorView()
        anchorView.backgroundColor = .clear
        anchorView.pasteConfiguration = UIPasteConfiguration(acceptableTypeIdentifiers: ArchiveNavigationController.pasteTypes)
        anchorView.anchor = editMenuAnchor
        anchorView.translatesAutoresizingMaskIntoConstraints = false
        collectionView.addSubview(anchorView)
        NSLayoutConstraint.activate([
            anchorView.leadingAnchor.constraint(equalTo: collectionView.frameLayoutGuide.leadingAnchor),
            anchorView.trailingAnchor.constraint(equalTo: collectionView.frameLayoutGuide.trailingAnchor),
            anchorView.topAnchor.constraint(equalTo: collectionView.frameLayoutGuide.topAnchor),
            anchorView.bottomAnchor.constraint(equalTo: collectionView.frameLayoutGuide.bottomAnchor),
        ])
        editMenuAnchor.attach(to: anchorView)
        editMenuView = anchorView
        let press = UILongPressGestureRecognizer(target: self, action: #selector(emptySpacePressed(_:)))
        press.delegate = self
        collectionView.addGestureRecognizer(press)
        emptySpacePress = press
        enableDragAndDrop()
    }

    /// The path of the row at `indexPath`.
    func rowID(at indexPath: IndexPath) -> String? {
        dataSource.itemIdentifier(for: indexPath)
    }

    /// The paths the data source lists, in order.
    var listedIDs: [String] { dataSource.snapshot().itemIdentifiers }

    /// The level's rows, Select mode and selection, whether the archive takes edits, and its empty state,
    /// as `FolderScreen` has them now.
    func apply(rows newRows: [ArchiveListRow], isSelecting: Bool, selection: Set<String>, canEdit newCanEdit: Bool,
               emptyState newEmptyState: ArchiveListEmptyState?) {
        loadViewIfNeeded()
        isApplying = true
        defer { isApplying = false }
        // Before the rows: cells the snapshot below makes read it. The cells already made, which the same
        // rows leave alone, get it here.
        if newCanEdit != canEdit {
            canEdit = newCanEdit
            var snapshot = dataSource.snapshot()
            if !snapshot.itemIdentifiers.isEmpty {
                snapshot.reconfigureItems(snapshot.itemIdentifiers)
                dataSource.apply(snapshot, animatingDifferences: false)
            }
        }
        // `ArchiveListRowCache` hands out the same array until the rows change, so a selection tap
        // compares storage, not 10k rows.
        if newRows != appliedRows {
            appliedRows = newRows
            let update = ArchiveListUpdate.between(rows, newRows)
            rows = Dictionary(newRows.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
            if update.ids != ids || !update.reconfigured.isEmpty {
                var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
                snapshot.appendSections([0])
                snapshot.appendItems(update.ids)
                snapshot.reconfigureItems(update.reconfigured)
                dataSource.apply(snapshot, animatingDifferences: view.window != nil)
                snapshotApplyCount += 1
                ids = update.ids
            }
        }
        if newEmptyState != emptyState {
            emptyState = newEmptyState
            collectionView.backgroundView = newEmptyState.map(emptyView)
        }
        if collectionView.isEditing != isSelecting {
            collectionView.isEditing = isSelecting
        }
        let shown = Set((collectionView.indexPathsForSelectedItems ?? []).compactMap(dataSource.itemIdentifier(for:)))
        let change = ArchiveListSelectionChange.from(shown: shown, wanted: selection, isSelecting: isSelecting, in: ids)
        for id in change.deselect {
            if let indexPath = dataSource.indexPath(for: id) { collectionView.deselectItem(at: indexPath, animated: false) }
        }
        for id in change.select {
            if let indexPath = dataSource.indexPath(for: id) {
                collectionView.selectItem(at: indexPath, animated: false, scrollPosition: [])
            }
        }
    }

    /// The stock empty view with the `List` overlay's texts, behind the cells, so touches and drops
    /// reach the collection view.
    private func emptyView(_ emptyState: ArchiveListEmptyState) -> UIView {
        let configuration: UIContentUnavailableConfiguration
        switch emptyState {
        case .noItems(let offersAdding):
            var empty = UIContentUnavailableConfiguration.empty()
            empty.image = UIImage(systemName: "doc.zipper")
            empty.text = String(localized: "No Items")
            empty.secondaryText = offersAdding ? String(localized: "Tap ＋ or drop files here to add them.") : nil
            configuration = empty
        case .noResults(let text):
            var searched = UIContentUnavailableConfigurationState(traitCollection: traitCollection)
            searched.searchText = text
            configuration = UIContentUnavailableConfiguration.search().updated(for: searched)
        }
        let view = UIContentUnavailableView(configuration: configuration)
        view.isUserInteractionEnabled = false
        return view
    }

    // MARK: - Bars

    /// The large title, the search field's hiding and the bars' scroll-edge look follow this list:
    /// set on the level's view controller in the navigation stack (the root's document view controller,
    /// a pushed level's hosting controller).
    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        registerScrollView()
    }

    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        registerScrollView()
        presentShareIfNeeded()
    }

    private func registerScrollView() {
        var level: UIViewController = self
        while let parent = level.parent, !(parent is UINavigationController) { level = parent }
        guard level !== self, level.parent != nil else { return }
        level.setContentScrollView(collectionView, for: .top)
        level.setContentScrollView(collectionView, for: .bottom)
    }

    /// The document's (the name alert's own while it is up), as the level's hosting controller hands
    /// out: should the collection view or a cell hold the key focus, ⌘Z and the system's undo find it
    /// here before the level's SwiftUI hosting view, whose undo manager is not the document's.
    override var undoManager: UndoManager? { state.responderUndoManager }

    // MARK: - Tap and selection

    /// Only in Select mode: a tap outside it opens the row (`performPrimaryActionForItemAt`). A held drag's
    /// spring loading selects too: that opens the folder (`springOpen`).
    func collectionView(_ collectionView: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool {
        collectionView.isEditing || collectionView.hasActiveDrop
    }

    /// A folder opens; an archive inside the archive opens as one; any other file opens in the preview.
    func collectionView(_ collectionView: UICollectionView, performPrimaryActionForItemAt indexPath: IndexPath) {
        guard !collectionView.isEditing, let id = dataSource.itemIdentifier(for: indexPath) else { return }
        if collectionView.hasActiveDrop { return springOpen(id) }
        let state = state
        Task { await state.open(id) }
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        guard !isApplying, let id = dataSource.itemIdentifier(for: indexPath) else { return }
        if collectionView.isEditing {
            state.selection.insert(id)
        } else if collectionView.hasActiveDrop {
            collectionView.deselectItem(at: indexPath, animated: false)
            springOpen(id)
        }
    }

    func collectionView(_ collectionView: UICollectionView, didDeselectItemAt indexPath: IndexPath) {
        guard !isApplying, collectionView.isEditing, let id = dataSource.itemIdentifier(for: indexPath) else { return }
        state.selection.remove(id)
    }

    /// A two-finger pan selects rows, starting Select mode.
    func collectionView(_ collectionView: UICollectionView,
                        shouldBeginMultipleSelectionInteractionAt indexPath: IndexPath) -> Bool {
        true
    }

    func collectionView(_ collectionView: UICollectionView, didBeginMultipleSelectionInteractionAt indexPath: IndexPath) {
        state.isSelecting = true
        collectionView.isEditing = true
    }

    // MARK: - Context menus

    /// The pressed row's menu, built as it comes up, so its gates are read then; none on empty space.
    func collectionView(_ collectionView: UICollectionView, contextMenuConfigurationForItemsAt indexPaths: [IndexPath],
                        point: CGPoint) -> UIContextMenuConfiguration? {
        guard let indexPath = collectionView.indexPathForItem(at: point) ?? indexPaths.first,
              let id = dataSource.itemIdentifier(for: indexPath), rowMenu(for: id) != nil else { return nil }
        return UIContextMenuConfiguration(identifier: id as NSString, previewProvider: nil) { [weak self] _ in
            self?.rowMenu(for: id)?.menu
        }
    }

    /// The pressed row alone lifts, also when Select mode hands in the whole selection: its menu acts on it only.
    func collectionView(_ collectionView: UICollectionView, contextMenuConfiguration configuration: UIContextMenuConfiguration,
                        highlightPreviewForItemAt indexPath: IndexPath) -> UITargetedPreview? {
        rowPreview(for: configuration, at: indexPath)
    }

    func collectionView(_ collectionView: UICollectionView, contextMenuConfiguration configuration: UIContextMenuConfiguration,
                        dismissalPreviewForItemAt indexPath: IndexPath) -> UITargetedPreview? {
        rowPreview(for: configuration, at: indexPath)
    }

    /// The cell of the row a menu is for (its configuration's identifier); none for any other row.
    func rowPreview(for configuration: UIContextMenuConfiguration, at indexPath: IndexPath) -> UITargetedPreview? {
        guard let id = rowID(at: indexPath), id == configuration.identifier as? String,
              let cell = collectionView.cellForItem(at: indexPath), cell.window != nil else { return nil }
        return UITargetedPreview(view: cell)
    }

    /// The menu of the row at `path`, as the archive has it now; nil once the item has gone.
    func rowMenu(for path: String) -> ArchiveRowMenu? {
        guard let item = state.model?.item(at: path) else { return nil }
        return ArchiveRowMenu(item: item, state: state, extractTo: extractTo)
    }

    /// A long press begins only off the rows: on a row the context menu takes it.
    func beginsEmptySpaceMenu(at point: CGPoint) -> Bool {
        collectionView.indexPathForItem(at: point) == nil
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === emptySpacePress else { return true }
        return beginsEmptySpaceMenu(at: gestureRecognizer.location(in: collectionView))
    }

    /// ＋'s Paste at the finger, built at the press: the gates as they are then.
    @objc private func emptySpacePressed(_ press: UILongPressGestureRecognizer) {
        guard press.state == .began else { return }
        let path = path
        editMenuAnchor.present(ArchiveEmptySpaceMenu.menu(for: state, into: path), at: press.location(in: editMenuView)) {
            [weak state] providers in state?.startPaste(providers, into: path)
        }
    }

    // MARK: - Share

    /// The share sheet for a row of this level (`ScreenState.shareRequest`): a popover on the row, a sheet
    /// in compact width. Closing it clears the request; a request that goes away closes it. Held until
    /// the list is on screen.
    func applyShare(_ request: ShareRequest?) {
        shareRequest = request
        presentShareIfNeeded()
    }

    private func presentShareIfNeeded() {
        if let presented = presentedShare, presented.id != shareRequest?.id {
            presentedShare = nil
            if presented.controller.presentingViewController != nil, !presented.controller.isBeingDismissed {
                presented.controller.dismiss(animated: true)
            }
        }
        guard presentedShare == nil, let request = shareRequest, case .row(let rowPath) = request.anchor,
              request.anchor.folder == path, view.window != nil else { return }
        var top: UIViewController = self
        while let parent = top.parent { top = parent }
        if let other = top.presentedViewController {
            // Something else is up: tried again once its transition ends (a dismissal only starts on the
            // next turn, so `isBeingDismissed` is still false here); one that stays up drops the request,
            // as nothing would bring it back.
            if let coordinator = other.transitionCoordinator {
                coordinator.animate(alongsideTransition: nil) { [weak self] _ in self?.presentShareIfNeeded() }
            } else if state.shareRequest?.id == request.id {
                state.shareRequest = nil
            }
            return
        }

        let share = UIActivityViewController(activityItems: request.urls, applicationActivities: nil)
        let id = request.id
        let finish: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            if presentedShare?.id == id { presentedShare = nil }
            if state.shareRequest?.id == id { state.shareRequest = nil }
        }
        share.completionWithItemsHandler = { _, _, _, _ in
            Task { @MainActor in finish() }
        }
        if traitCollection.horizontalSizeClass == .compact {
            // As a popover adapts there: a sheet, half height first.
            share.modalPresentationStyle = .pageSheet
            share.sheetPresentationController?.detents = [.medium(), .large()]
        } else {
            share.modalPresentationStyle = .popover
            anchorPopover(share.popoverPresentationController, onRow: rowPath)
        }
        presentedShare = (id, share)
        present(share, animated: true)
        if share.presentingViewController == nil { presentedShare = nil }
    }

    /// On the row's cell, scrolled into view first; on the list's middle while it has no cell.
    private func anchorPopover(_ popover: UIPopoverPresentationController?, onRow rowPath: String) {
        guard let popover else { return }
        if let indexPath = dataSource.indexPath(for: rowPath),
           !collectionView.indexPathsForVisibleItems.contains(indexPath) {
            collectionView.scrollToItem(at: indexPath, at: .centeredVertically, animated: false)
            collectionView.layoutIfNeeded()
        }
        if let indexPath = dataSource.indexPath(for: rowPath), let cell = collectionView.cellForItem(at: indexPath) {
            popover.sourceView = cell
            popover.sourceRect = cell.bounds
        } else {
            popover.sourceView = collectionView
            popover.sourceRect = CGRect(x: collectionView.bounds.midX, y: collectionView.bounds.midY,
                                        width: 0, height: 0)
        }
        popover.adaptiveSheetPresentationController.detents = [.medium(), .large()]
    }

    // MARK: - Swipe

    /// Delete, while the archive can be edited and Select mode is off. Refused (the swipe just closes)
    /// while editing waits on an operation (`ScreenState.allowsEditing`).
    private func swipeActions(at indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard state.canEdit, !collectionView.isEditing, let id = dataSource.itemIdentifier(for: indexPath) else {
            return nil
        }
        let delete = UIContextualAction(style: .destructive, title: String(localized: "Delete")) { [weak self] _, _, done in
            done(self?.deleteRow(id) ?? false)
        }
        delete.image = UIImage(systemName: "trash")
        return UISwipeActionsConfiguration(actions: [delete])
    }

    /// The swipe's and VoiceOver's Delete: whether the row was removed (`ScreenState.delete`).
    private func deleteRow(_ id: String) -> Bool {
        state.delete([id])
    }
}

/// A row's cell: `EntryRow` as one Button, identified by its path; taps go to the cell. VoiceOver reads
/// that element, not the cell, so it carries what the cell has: the selected trait in Select mode, and
/// the swipe's Delete as an action outside it.
final class ArchiveListCell: UICollectionViewListCell {
    /// The row shown.
    var row: ArchiveListRow? {
        didSet { if row != oldValue { setNeedsUpdateConfiguration() } }
    }
    /// The archive takes edits (`ScreenState.canEdit`): outside Select mode VoiceOver offers Delete.
    var canDelete = false {
        didSet { if canDelete != oldValue { setNeedsUpdateConfiguration() } }
    }
    var delete: @MainActor () -> Void = {}

    override func updateConfiguration(using state: UICellConfigurationState) {
        super.updateConfiguration(using: state)
        guard let row else { return }
        let offersDelete = !state.isEditing && canDelete
        let delete = delete
        contentConfiguration = UIHostingConfiguration {
            EntryRow(item: row.entryItem, detail: row.detail, spokenDetail: row.spokenDetail)
                .foregroundStyle(.primary)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(state.isSelected ? [.isButton, .isSelected] : .isButton)
                .accessibilityIdentifier(row.path)
                .accessibilityActions {
                    if offersDelete {
                        Button("Delete", action: delete)
                    }
                }
        }
    }
}
