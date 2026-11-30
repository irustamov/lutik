import SwiftUI
import UIKit

/// A folder level's rows on a stock UIKit collection view (`ArchiveListController`), in place of the
/// SwiftUI `List`, whose drag controller takes every drag that starts in it as a reorder, so a row
/// can't be dropped onto a folder row. `FolderScreen` passes
/// plain values; a change runs its body again, and the controller applies them.
struct ArchiveListView: UIViewControllerRepresentable {
    let state: ScreenState
    /// The folder this level lists.
    let path: String
    let rows: [ArchiveListRow]
    let isSelecting: Bool
    let selection: Set<String>
    /// `ScreenState.canEdit`: the rows offer VoiceOver's Delete.
    let canEdit: Bool
    /// What the level shows while it lists no rows.
    let emptyState: ArchiveListEmptyState?
    /// A row menu's Extract To…: asks for the folder, then extracts these paths.
    let extractTo: @MainActor ([String]) -> Void
    /// `ScreenState.shareRequest`: the share sheet on a row of this level.
    let shareRequest: ShareRequest?

    func makeUIViewController(context: Context) -> ArchiveListController {
        ArchiveListController(state: state, path: path)
    }

    func updateUIViewController(_ controller: ArchiveListController, context: Context) {
        controller.apply(rows: rows, isSelecting: isSelecting, selection: selection, canEdit: canEdit,
                         emptyState: emptyState)
        controller.extractTo = extractTo
        controller.applyShare(shareRequest)
    }
}

/// One row of the UIKit list: what its cell shows, cheap to compare (an `ArchiveItem` holds its
/// folder's whole subtree in `children`).
struct ArchiveListRow: Hashable, Sendable {
    let path: String
    let name: String
    let isDirectory: Bool
    let isPendingAddition: Bool
    /// `ScreenState.rowDetail`: a folder's object count or a file's size.
    let detail: String
    /// `ScreenState.rowSpokenDetail`: what VoiceOver reads for `detail`.
    let spokenDetail: String

    init(item: ArchiveItem, detail: String, spokenDetail: String) {
        path = item.path
        name = item.name
        isDirectory = item.isDirectory
        isPendingAddition = item.isPendingAddition
        self.detail = detail
        self.spokenDetail = spokenDetail
    }

    /// The item `EntryRow` shows: it reads only the name, the kind of row and the pending mark.
    var entryItem: ArchiveItem {
        ArchiveItem(path: path, name: name, isDirectory: isDirectory, size: nil, kind: "", modificationDate: nil,
                    isPendingAddition: isPendingAddition, children: nil)
    }
}

/// What a level that lists no rows shows behind them, as the `List`'s overlay did
/// (`ArchiveListController` shows it on a `UIContentUnavailableView`).
enum ArchiveListEmptyState: Equatable {
    /// An empty folder; `offersAdding`: it says how to add items (the archive can be edited).
    case noItems(offersAdding: Bool)
    /// The search finds nothing.
    case noResults(String)

    /// For a level listing `rowCount` rows.
    static func forLevel(rowCount: Int, searchText: String, canEdit: Bool) -> ArchiveListEmptyState? {
        guard rowCount == 0 else { return nil }
        return searchText.isEmpty ? .noItems(offersAdding: canEdit) : .noResults(searchText)
    }
}

/// What a new set of rows changes in the list: the identifiers in order (paths; a repeated one is
/// left out, the data source refuses it), and those of rows still listed whose content changed.
struct ArchiveListUpdate: Equatable {
    var ids: [String]
    var reconfigured: [String]

    static func between(_ old: [String: ArchiveListRow], _ new: [ArchiveListRow]) -> ArchiveListUpdate {
        var seen = Set<String>()
        var update = ArchiveListUpdate(ids: [], reconfigured: [])
        update.ids.reserveCapacity(new.count)
        for row in new where seen.insert(row.path).inserted {
            update.ids.append(row.path)
            if let before = old[row.path], before != row { update.reconfigured.append(row.path) }
        }
        return update
    }
}

/// The selection `apply` gives the list's cells, from the state's: what to select and deselect, in
/// list order. Outside Select mode nothing is selected.
struct ArchiveListSelectionChange: Equatable {
    var select: [String]
    var deselect: [String]

    static func from(shown: Set<String>, wanted: Set<String>, isSelecting: Bool,
                     in ids: [String]) -> ArchiveListSelectionChange {
        let wanted = isSelecting ? wanted : []
        return ArchiveListSelectionChange(select: ids.filter { wanted.contains($0) && !shown.contains($0) },
                                          deselect: ids.filter { shown.contains($0) && !wanted.contains($0) })
    }
}

/// A level's list rows, kept until the sorted rows they come from change, so a body rebuild that doesn't
/// change them (a selection tap) makes no new details. Keyed as `SortedLevelCache` is.
@MainActor final class ArchiveListRowCache {
    private struct Key: Equatable {
        var revision: Int
        var path: String
        var searchText: String
        var order: FolderSortOrder
    }

    private weak var model: ArchiveModel?
    private var key: Key?
    private var rows: [ArchiveListRow] = []

    func rows(_ items: [ArchiveItem], of model: ArchiveModel, path: String, searchText: String,
              order: FolderSortOrder, make: (ArchiveItem) -> ArchiveListRow) -> [ArchiveListRow] {
        let key = Key(revision: model.itemsRevision, path: path, searchText: searchText, order: order)
        if model === self.model, key == self.key { return rows }
        rows = items.map(make)
        self.model = model
        self.key = key
        return rows
    }
}
