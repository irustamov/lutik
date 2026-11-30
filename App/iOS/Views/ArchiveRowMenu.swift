import UIKit

/// A row's context menu on the UIKit list (`ArchiveListController`), with the order, titles, symbols,
/// gates and `ScreenState` calls the SwiftUI `List` row's `.contextMenu` had before the UIKit list
/// replaced it. Built when the menu comes up, so the gates are read as they are then.
/// Group 1 is off while Extract's conflict questions are open (`allowsPresenting`), each item also by its
/// own gate; group 2 (after a divider) is there only while the archive takes edits (`canEdit`).
@MainActor struct ArchiveRowMenu {
    struct Item {
        let title: String
        let symbol: String
        var isDisabled = false
        var isDestructive = false
        let action: @MainActor () -> Void
    }

    var groups: [[Item]]

    /// The menu for the row of `item`. `extractTo`: Extract To…'s folder question (`FolderScreen`'s).
    init(item: ArchiveItem, state: ScreenState, extractTo: @escaping @MainActor ([String]) -> Void) {
        let path = item.path
        var presenting: [Item] = []
        // An archive inside the archive (#6): Open, as a tap does; Preview stays for Quick Look.
        if state.opening(for: item) == .nestedArchive {
            presenting.append(Item(title: String(localized: "Open"), symbol: "arrow.up.forward.square") {
                Task { await state.openNested(path) }
            })
            // iPad with multiple windows (#6 S4): the copy in a window of its own.
            if state.offersOpenInNewWindow {
                presenting.append(Item(title: String(localized: "Open in New Window"), symbol: "macwindow.badge.plus") {
                    Task { await state.openNested(path, inNewWindow: true) }
                })
            }
        }
        if !item.isDirectory {
            presenting.append(Item(title: String(localized: "Preview"), symbol: "eye") {
                Task { await state.preview(path) }
            })
        }
        presenting.append(Item(title: String(localized: "Extract Here"), symbol: "arrow.down.doc",
                               isDisabled: !state.canExtractHere([path])) {
            Task { await state.extractHere([path]) }
        })
        presenting.append(Item(title: String(localized: "Extract To…"), symbol: "folder",
                               isDisabled: !state.canExtract) {
            extractTo([path])
        })
        presenting.append(Item(title: String(localized: "Share"), symbol: "square.and.arrow.up") {
            Task { await state.share([path], from: .row(path)) }
        })
        // Extracts the item under the progress sheet: read-only archives too.
        presenting.append(Item(title: String(localized: "Copy"), symbol: "doc.on.doc",
                               isDisabled: !state.canCopy([path])) {
            Task { await state.copy([path]) }
        })
        if !state.allowsPresenting {
            for index in presenting.indices { presenting[index].isDisabled = true }
        }
        groups = [presenting]
        guard state.canEdit else { return }
        groups.append([
            Item(title: String(localized: "Rename"), symbol: "pencil", isDisabled: !state.allowsEditing) {
                state.beginRename(path)
            },
            Item(title: String(localized: "Move…"), symbol: "folder", isDisabled: !state.canAdd) {
                state.beginMove([path])
            },
            Item(title: String(localized: "Cut"), symbol: "scissors", isDisabled: !state.canCut([path])) {
                state.cut([path])
            },
            Item(title: String(localized: "Delete"), symbol: "trash", isDisabled: !state.allowsEditing,
                 isDestructive: true) {
                _ = state.delete([path])
            },
        ])
    }

    /// The first group at the top, each later one inline after a divider.
    var menu: UIMenu {
        let sections = groups.map { $0.map(Self.action) }
        return UIMenu(children: (sections.first ?? []) + sections.dropFirst().map {
            UIMenu(options: .displayInline, children: $0)
        })
    }

    private static func action(_ item: Item) -> UIAction {
        var attributes: UIMenuElement.Attributes = []
        if item.isDisabled { attributes.insert(.disabled) }
        if item.isDestructive { attributes.insert(.destructive) }
        let action = item.action
        return UIAction(title: item.title, image: UIImage(systemName: item.symbol), attributes: attributes) { _ in
            action()
        }
    }
}
