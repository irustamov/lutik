import Foundation
import Testing
import KernirCore

private struct NoExtractor: InnerArchiveExtracting {
    func extract(archive: URL, path: String, to destination: URL, maxBytes: Int64) async throws {}
}

private func node(_ path: String, children: [ArchiveNode]? = nil) -> ArchiveNode {
    let entry = ArchiveEntry(path: path, isDirectory: children != nil, size: children == nil ? 10 : nil,
                             compressedSize: nil, modificationDate: nil)
    return ArchiveNode(entry: entry, children: children, totalSize: 10)
}

/// The double-click path of the outline: which row a selection opens.
@MainActor
struct ListingTableTests {
    private let nodes = [
        node("docs", children: [node("docs/inner.zip"), node("docs/readme.txt")]),
        node("top.zip"),
    ]
    private var stack: NestedPreviewStack {
        NestedPreviewStack(rootURL: URL(fileURLWithPath: "/tmp/kernir-ql-listing-root.zip"), rootContent: .tooLarge,
                           extractor: NoExtractor(), isArchive: { $0.name.hasSuffix(".zip") })
    }

    @Test func findsANestedRow() {
        #expect(ListingTable.node("docs/inner.zip", in: nodes)?.entry.path == "docs/inner.zip")
        #expect(ListingTable.openableNode(for: ["docs/inner.zip"], in: nodes, stack: stack, level: nil)?.entry.path
            == "docs/inner.zip")
        #expect(ListingTable.openableNode(for: ["top.zip"], in: nodes, stack: stack, level: nil)?.entry.path == "top.zip")
    }

    @Test func aFolderRowDoesNotOpen() {
        #expect(ListingTable.node("docs", in: nodes)?.entry.isDirectory == true)
        #expect(ListingTable.openableNode(for: ["docs"], in: nodes, stack: stack, level: nil) == nil)
    }

    @Test func aFileThatIsNotAnArchiveDoesNotOpen() {
        #expect(ListingTable.openableNode(for: ["docs/readme.txt"], in: nodes, stack: stack, level: nil) == nil)
    }

    @Test func anUnknownIdGivesNil() {
        #expect(ListingTable.node("nope.zip", in: nodes) == nil)
        #expect(ListingTable.openableNode(for: ["nope.zip"], in: nodes, stack: stack, level: nil) == nil)
    }

    /// A hidden parent's table (Return still reaches it) opens nothing once a level covers it.
    @Test func aCoveredLevelDoesNotOpen() async throws {
        let stack = stack
        await stack.open(try #require(ListingTable.node("top.zip", in: nodes)), from: nil)?.value
        let top = try #require(stack.topLevelID)
        #expect(ListingTable.openableNode(for: ["top.zip"], in: nodes, stack: stack, level: nil) == nil)
        #expect(ListingTable.openableNode(for: ["top.zip"], in: nodes, stack: stack, level: top)?.entry.path
            == "top.zip")
        stack.closeAll()
    }

    @Test func onlyASingleRowOpens() {
        #expect(ListingTable.openableNode(for: [], in: nodes, stack: stack, level: nil) == nil)
        #expect(ListingTable.openableNode(for: ["top.zip", "docs/inner.zip"], in: nodes, stack: stack, level: nil) == nil)
    }
}
