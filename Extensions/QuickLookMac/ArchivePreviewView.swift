import AppKit
import SwiftUI
import UniformTypeIdentifiers
import KernirCore

/// What Quick Look shows for an archive. The panel draws the file name and the
/// "Open with" button itself, so this view is only the summary and the outline.
/// An inner archive the user opened (double-click, #6) covers the outline, under a header pinned to the top with
/// Back and its name: a view-based preview has no window toolbar for a NavigationStack's back button.
/// The levels below stay mounted, only hidden, so Back shows the parent's outline as it was (expansion, scroll,
/// selection). At most 4 tables stay mounted (the root and 3 levels): the hidden ones only lay out, and NSOutlineView
/// builds the views of visible rows only.
/// Keyboard focus follows the top level: a push takes it off the parent's (now hidden) table, to the new table once
/// it is listed; Back gives it back to the parent's table.
struct ArchivePreviewView: View {
    let stack: NestedPreviewStack
    @FocusState private var focusedTable: TableFocus?

    var body: some View {
        VStack(spacing: 0) {
            if let top = stack.levels.last {
                LevelHeader(title: top.title) { stack.back() }
                Divider()
            }
            ZStack {
                PreviewContentView(content: stack.rootContent, stack: stack, level: nil, focus: $focusedTable)
                    .covered(!stack.levels.isEmpty)
                // One view (and outline) per level, by its id: a level opened again starts fresh.
                ForEach(stack.levels) { level in
                    LevelContentView(level: level, stack: stack, focus: $focusedTable)
                        .covered(level.id != stack.levels.last?.id)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // On changes only, never on appear: the preview must not take focus from Finder's own list.
        .onChange(of: stack.topLevelID) { focusedTable = Self.focusTarget(for: stack) }
        .onChange(of: stack.levels.last?.state) { focusedTable = Self.focusTarget(for: stack) }
    }

    /// The table that gets keyboard focus after a push or Back: the root's with no level open, the top level's once
    /// it is listed, and none (nil: the hidden parent's table lets go of it) while the top level loads or shows a
    /// placeholder.
    static func focusTarget(for stack: NestedPreviewStack) -> TableFocus? {
        guard let top = stack.levels.last else { return .root }
        guard case .loaded(.listing(let listing)) = top.state, !listing.isEmpty else { return nil }
        return .level(top.id)
    }
}

/// Which level's table has keyboard focus.
enum TableFocus: Hashable {
    case root
    case level(NestedPreviewStack.Level.ID)

    /// The focus value of the table of `level` (nil for the root).
    init(_ level: NestedPreviewStack.Level.ID?) {
        self = level.map(TableFocus.level) ?? .root
    }
}

private extension View {
    /// A level below the top one: kept mounted (with its state) but neither seen, heard nor clickable.
    /// Opacity, not a conditional `.hidden()`: switching between two branches would remount the view.
    func covered(_ isCovered: Bool) -> some View {
        frame(maxWidth: .infinity, maxHeight: .infinity)
            .opacity(isCovered ? 0 : 1)
            .accessibilityHidden(isCovered)
            .allowsHitTesting(!isCovered)
            .disabled(isCovered)
    }
}

/// Back and the opened inner archive's name.
private struct LevelHeader: View {
    let title: String
    let back: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: back) {
                Label(PreviewFormatting.backTitle, systemImage: "chevron.backward")
            }
            .keyboardShortcut("[", modifiers: .command)
            Text(title)
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.middle)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

/// An opened inner archive: its listing, a spinner while it is extracted and read, or why it can't be shown.
private struct LevelContentView: View {
    let level: NestedPreviewStack.Level
    let stack: NestedPreviewStack
    let focus: FocusState<TableFocus?>.Binding

    var body: some View {
        switch level.state {
        case .loading:
            ProgressView()
                .accessibilityLabel(PreviewFormatting.loadingLabel)
        case .loaded(let content):
            PreviewContentView(content: content, stack: stack, level: level.id, focus: focus)
        case .failed:
            ContentUnavailableView(PreviewFormatting.cantPreviewTitle, systemImage: "exclamationmark.triangle",
                                   description: Text(PreviewFormatting.cantPreviewDescription))
        }
    }
}

/// One level's content: the listing or one of the placeholders.
private struct PreviewContentView: View {
    let content: PreviewContent
    let stack: NestedPreviewStack
    /// The level this content is, nil for the root.
    let level: NestedPreviewStack.Level.ID?
    let focus: FocusState<TableFocus?>.Binding

    var body: some View {
        VStack(spacing: 0) {
            switch content {
            case .listing(let listing) where listing.isEmpty:
                ContentUnavailableView(PreviewFormatting.emptyArchiveTitle, systemImage: "archivebox",
                                       description: Text(PreviewFormatting.formatName(listing.format)))
            case .listing(let listing):
                Text(PreviewFormatting.summary(listing))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                ListingTable(listing: listing, stack: stack, level: level, focus: focus)
                if listing.hiddenCount > 0 {
                    Text(PreviewFormatting.moreItems(listing.hiddenCount))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(8)
                }
            case .passwordProtected(let format):
                ContentUnavailableView(PreviewFormatting.passwordProtectedTitle, systemImage: "lock.fill",
                                       description: Text(PreviewFormatting.formatName(format)))
            case .volumePart(let openedPart):
                ContentUnavailableView(PreviewFormatting.volumePartTitle(openedPart),
                                       systemImage: "square.stack.3d.up.slash",
                                       description: Text(PreviewFormatting.openInKernirDescription))
            case .tooLarge:
                ContentUnavailableView(PreviewFormatting.tooLargeTitle, systemImage: "tray.full",
                                       description: Text(PreviewFormatting.openInKernirDescription))
            case .notEnoughSpace(let shortfall):
                ContentUnavailableView(
                    PreviewFormatting.notEnoughSpaceTitle, systemImage: "externaldrive.badge.exclamationmark",
                    description: Text(PreviewFormatting.notEnoughSpaceDescription(shortfall: shortfall)))
            }
        }
    }
}

/// The outline. With drill-in on, rows are selectable and a double-click (or Return) on an archive row opens it;
/// with it off, the table is the plain, unselectable one. Only the top level's rows open (`stack` checks `level`).
struct ListingTable: View {
    let listing: PreviewListing
    let stack: NestedPreviewStack
    /// The level this table lists, nil for the root.
    let level: NestedPreviewStack.Level.ID?
    let focus: FocusState<TableFocus?>.Binding
    @State private var selection = Set<ArchiveNode.ID>()

    var body: some View {
        Group {
            if stack.isDrillInEnabled {
                Table(listing.nodes, children: \.children, selection: $selection) { columns }
                    .contextMenu(forSelectionType: ArchiveNode.ID.self) { _ in
                        // No menu: only the primary action.
                    } primaryAction: { ids in
                        open(ids)
                    }
            } else {
                Table(listing.nodes, children: \.children) { columns }
            }
        }
        .tableColumnHeaders(.hidden)
        // On the table itself (a Group passes modifiers to its child), not on a container.
        .focused(focus, equals: TableFocus(level))
    }

    @TableColumnBuilder<ArchiveNode, Never>
    private var columns: some TableColumnContent<ArchiveNode, Never> {
        TableColumn(String(localized: "Name", bundle: PreviewFormatting.bundle,
                           comment: "Quick Look column title: file or folder name. The preview hides the header row.")) { node in
            Label {
                Text(node.entry.name)
            } icon: {
                Image(nsImage: Self.icon(for: node.entry))
                    .resizable()
                    .frame(width: 16, height: 16)
            }
            .accessibilityActions {
                if stack.canOpen(node, from: level) {
                    Button(PreviewFormatting.openActionName) { stack.open(node, from: level) }
                }
            }
        }
        TableColumn(String(localized: "Size", bundle: PreviewFormatting.bundle,
                           comment: "Quick Look column title: file size. The preview hides the header row.")) { node in
            Text(PreviewFormatting.size(node.totalSize))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        // A minimum, not a fixed width: localized sizes ("1 023,5 Ko") and titles can be longer.
        .width(min: 70, ideal: 90)
    }

    /// Opens the one double-clicked row when it is an archive that can open from this level.
    private func open(_ ids: Set<ArchiveNode.ID>) {
        guard let node = Self.openableNode(for: ids, in: listing.nodes, stack: stack, level: level) else { return }
        stack.open(node, from: level)
    }

    /// The row a double-click on `ids` in the table of `level` (nil for the root) opens: only a single row, and only
    /// one `stack` can open (not a folder, and only while `level` is the top one).
    static func openableNode(for ids: Set<ArchiveNode.ID>, in nodes: [ArchiveNode], stack: NestedPreviewStack,
                             level: NestedPreviewStack.Level.ID?) -> ArchiveNode? {
        guard ids.count == 1, let id = ids.first, let node = node(id, in: nodes),
              stack.canOpen(node, from: level) else {
            return nil
        }
        return node
    }

    /// The row with `id` at any depth of the outline, or nil.
    static func node(_ id: ArchiveNode.ID, in nodes: [ArchiveNode]) -> ArchiveNode? {
        for node in nodes {
            if node.id == id { return node }
            if let children = node.children, let found = Self.node(id, in: children) { return found }
        }
        return nil
    }

    private static func icon(for entry: ArchiveEntry) -> NSImage {
        if entry.isDirectory { return NSWorkspace.shared.icon(for: .folder) }
        let ext = (entry.name as NSString).pathExtension
        return NSWorkspace.shared.icon(for: UTType(filenameExtension: ext) ?? .data)
    }
}
