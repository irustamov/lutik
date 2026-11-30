import SwiftUI
import KernirCore

/// What Quick Look shows for an archive in the Files app: the summary header and the outline.
/// With drill-in on (#6), an archive row is a NavigationLink: it pushes the inner archive's listing, and the system
/// back button (or a swipe) pops it, cancelling its extraction and deleting its files. The NavigationStack's bar is
/// our own, below Quick Look's (the extension's view is hosted inside Quick Look's, never in its navigation
/// controller), so it is hidden at the top level and shows only for inner levels: Back and the inner archive's name.
/// With drill-in off, the plain listing, as before.
struct ArchivePreviewView: View {
    @Bindable var stack: NestedPreviewStack

    var body: some View {
        if stack.isDrillInEnabled {
            // Read here so that a pop, a push or a refused set (pathRevision) re-renders this and re-reads the path.
            let _ = stack.navigationPath
            NavigationStack(path: $stack.navigationPath) {
                PreviewContentView(content: stack.rootContent, stack: stack, level: nil)
                    .toolbar(.hidden, for: .navigationBar)
                    .navigationDestination(for: NestedPreviewRoute.self) { route in
                        LevelView(route: route, stack: stack)
                    }
            }
        } else {
            PreviewContentView(content: stack.rootContent, stack: stack, level: nil)
        }
    }
}

/// A pushed inner archive: a spinner while it is extracted and read, its listing, or why it can't be shown.
private struct LevelView: View {
    let route: NestedPreviewRoute
    let stack: NestedPreviewStack
    /// The level as last seen open. Back pops it before the pop animation, and the outgoing screen keeps showing it.
    @State private var lastSeen: NestedPreviewStack.Level?

    /// The open level pushed with `route`; nil once it is popped. Once seen, matched by its id: a row reopened while
    /// this screen's pop still animates pushes a new level with the same route, which isn't this screen's.
    private var openLevel: NestedPreviewStack.Level? {
        stack.level(for: route, seen: lastSeen?.id)
    }

    var body: some View {
        content(openLevel ?? lastSeen)
            .onChange(of: openLevel, initial: true) { _, level in
                if let level { lastSeen = level }
            }
    }

    @ViewBuilder
    private func content(_ level: NestedPreviewStack.Level?) -> some View {
        if let level {
            Group {
                switch level.state {
                case .loading:
                    ProgressView()
                        .accessibilityLabel(PreviewFormatting.loadingLabel)
                case .loaded(let content):
                    PreviewContentView(content: content, stack: stack, level: level)
                case .failed:
                    ContentUnavailableView(PreviewFormatting.cantPreviewTitle, systemImage: "exclamationmark.triangle",
                                           description: Text(PreviewFormatting.cantPreviewDescription))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(level.title)
            .navigationBarTitleDisplayMode(.inline)
        } else {
            ProgressView()
                .accessibilityLabel(PreviewFormatting.loadingLabel)
        }
    }
}

/// One level's content (the root's too): the listing or one of the placeholders.
private struct PreviewContentView: View {
    let content: PreviewContent
    let stack: NestedPreviewStack
    /// The level this content is, nil for the root. The level itself, not its id: after a pop it is no longer in the
    /// stack, and its links go by its depth, so the outgoing screen's rows keep their chevrons.
    let level: NestedPreviewStack.Level?

    var body: some View {
        switch content {
        case .listing(let listing) where listing.isEmpty:
            ContentUnavailableView(PreviewFormatting.emptyArchiveTitle, systemImage: "archivebox",
                                   description: Text(PreviewFormatting.formatName(listing.format)))
        case .listing(let listing):
            List {
                Section {
                    OutlineGroup(listing.nodes, children: \.children) { node in
                        if let route = stack.route(for: node, in: level) {
                            // Kept while something loads (disabled), so the rows don't shift on Back.
                            NavigationLink(value: route) { Row(node: node) }
                                .disabled(stack.isBusy)
                        } else {
                            Row(node: node)
                        }
                    }
                } header: {
                    Text(PreviewFormatting.summary(listing))
                } footer: {
                    if listing.hiddenCount > 0 {
                        Text(PreviewFormatting.moreItems(listing.hiddenCount))
                    }
                }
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

private struct Row: View {
    let node: ArchiveNode

    var body: some View {
        HStack {
            Label(node.entry.name, systemImage: node.entry.isDirectory ? "folder" : "doc")
            Spacer()
            Text(PreviewFormatting.size(node.totalSize))
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }
}

#if DEBUG
private func previewListing(hidden: Int = 0, empty: Bool = false) -> PreviewListing {
    let entries: [ArchiveEntry] = empty ? [] : [
        ArchiveEntry(path: "Docs", isDirectory: true, size: nil, compressedSize: nil, modificationDate: nil),
        ArchiveEntry(path: "Docs/Readme.txt", isDirectory: false, size: 2_048, compressedSize: nil, modificationDate: nil),
        ArchiveEntry(path: "photo.jpg", isDirectory: false, size: 3_400_000, compressedSize: nil, modificationDate: nil),
    ]
    return PreviewListing(format: .zip, nodes: Archive.tree(from: entries), totalCount: entries.count + hidden,
                          totalSize: 3_402_048, hiddenCount: hidden)
}

@MainActor private func previewView(_ content: PreviewContent) -> ArchivePreviewView {
    ArchivePreviewView(stack: NestedPreviewStack(rootURL: URL(fileURLWithPath: "/tmp/preview.zip"),
                                                 rootContent: content, extractor: nil))
}

#Preview("Listing") { previewView(.listing(previewListing())) }
#Preview("Truncated") { previewView(.listing(previewListing(hidden: 1_234))) }
#Preview("Empty") { previewView(.listing(previewListing(empty: true))) }
#Preview("Password") { previewView(.passwordProtected(.zip)) }
#Preview("Split part") { previewView(.volumePart(openedPart: 2)) }
#Preview("Too large") { previewView(.tooLarge) }
#Preview("Not enough space") { previewView(.notEnoughSpace(shortfall: 1_500_000_000)) }
#endif
