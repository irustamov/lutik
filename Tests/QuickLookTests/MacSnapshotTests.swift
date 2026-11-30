import AppKit
import SwiftUI
import Testing
import KernirCore

/// Snapshot stand-in for the engine: copies `source`, waits until cancelled, or fails like a damaged archive.
private struct SnapshotExtractor: InnerArchiveExtracting {
    enum Mode: Sendable { case copy(URL), waitUntilCancelled, fail }
    let mode: Mode

    func extract(archive: URL, path: String, to destination: URL, maxBytes: Int64) async throws {
        switch mode {
        case .copy(let source): try FileManager.default.copyItem(at: source, to: destination)
        case .waitUntilCancelled: try await Task.sleep(for: .seconds(600))
        case .fail: throw ArchiveError.corrupted("snapshot")
        }
    }
}

/// Renders every macOS preview state offscreen and writes PNGs for visual review.
@MainActor
struct MacSnapshotTests {
    static let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("kernir-ql-snapshots", isDirectory: true)
    private static let appearances: [(String, NSAppearance.Name)] = [("light", .aqua), ("dark", .darkAqua)]
    private static let innerFixture = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/zip/deflate.zip")
    private static let rootURL = URL(fileURLWithPath: "/tmp/kernir-ql-snapshot-root.zip")

    @Test func rendersAllStates() throws {
        let sample = PreviewLoader.listing(for: SampleArchive())
        let capped = PreviewLoader.listing(
            for: FakeArchive(entries: (0..<6_000).map {
                ArchiveEntry(path: "f\($0).txt", isDirectory: false, size: 1_000,
                             compressedSize: nil, modificationDate: nil)
            }))
        let states: [(String, PreviewContent, Bool)] = [
            ("sample", .listing(sample), false),
            ("sample-expanded", .listing(sample), true),
            ("empty", .listing(PreviewLoader.listing(for: FakeArchive(entries: []))), false),
            ("password", .passwordProtected(.sevenZip), false),
            ("capped", .listing(capped), false),
            ("volume-part", .volumePart(openedPart: 2), false),
            ("too-large", .tooLarge, false),
            ("not-enough-space", .notEnoughSpace(shortfall: 1_500_000_000), false),
        ]
        for (name, content, expandAll) in states {
            let stack = NestedPreviewStack(rootURL: Self.rootURL, rootContent: content, extractor: nil)
            try snapshot(stack, name: name, expandAll: expandAll)
        }
    }

    /// An opened inner archive (#6): the Back header over its listing, while it loads, and when it can't be read.
    @Test func rendersNestedLevels() async throws {
        let root = PreviewContent.listing(PreviewLoader.listing(for: SampleArchive()))
        let entry = ArchiveEntry(path: "docs/inner.zip", isDirectory: false, size: 1_000, compressedSize: nil,
                                 modificationDate: nil)
        let row = ArchiveNode(entry: entry, children: nil, totalSize: 1_000)

        let listed = NestedPreviewStack(rootURL: Self.rootURL, rootContent: root,
                                        extractor: SnapshotExtractor(mode: .copy(Self.innerFixture)))
        await listed.open(row, from: listed.topLevelID)?.value
        guard case .loaded(.listing) = listed.levels.last?.state else {
            Issue.record("expected a listing, got \(String(describing: listed.levels.last?.state))"); return
        }
        try snapshot(listed, name: "nested-listing", expandAll: false)
        listed.closeAll()

        let loading = NestedPreviewStack(rootURL: Self.rootURL, rootContent: root,
                                         extractor: SnapshotExtractor(mode: .waitUntilCancelled))
        let task = try #require(loading.open(row, from: loading.topLevelID))
        #expect(loading.levels.last?.state == .loading)
        try snapshot(loading, name: "nested-loading", expandAll: false)
        loading.closeAll()
        await task.value

        let failed = NestedPreviewStack(rootURL: Self.rootURL, rootContent: root,
                                        extractor: SnapshotExtractor(mode: .fail))
        await failed.open(row, from: failed.topLevelID)?.value
        #expect(failed.levels.last?.state == .failed)
        try snapshot(failed, name: "nested-failed", expandAll: false)
        failed.closeAll()
    }

    /// Back shows the parent exactly as it was: the same outline, still expanded, not a fresh collapsed one.
    /// Keyboard focus leaves the hidden parent's outline on the push and comes back to it on Back.
    @Test func backKeepsTheParentOutline() async throws {
        let root = PreviewContent.listing(PreviewLoader.listing(for: SampleArchive()))
        let entry = ArchiveEntry(path: "docs/inner.zip", isDirectory: false, size: 1_000, compressedSize: nil,
                                 modificationDate: nil)
        let row = ArchiveNode(entry: entry, children: nil, totalSize: 1_000)
        let stack = NestedPreviewStack(rootURL: Self.rootURL, rootContent: root,
                                       extractor: SnapshotExtractor(mode: .copy(Self.innerFixture)))
        let (window, hosting) = host(ArchivePreviewView(stack: stack), appearance: NSAppearance(named: .aqua)!)
        defer { window.close(); stack.closeAll() }
        settle(hosting)
        let outline = try #require(firstOutlineView(in: hosting))
        let collapsedRows = outline.numberOfRows
        outline.expandItem(nil, expandChildren: true)
        let expandedRows = outline.numberOfRows
        #expect(expandedRows > collapsedRows)
        #expect(window.makeFirstResponder(outline))

        await stack.open(row, from: stack.topLevelID)?.value
        settle(hosting)
        #expect(stack.levels.count == 1)
        guard case .loaded(.listing) = stack.levels.last?.state else {
            Issue.record("expected a listing, got \(String(describing: stack.levels.last?.state))"); return
        }
        let outlines = outlineViews(in: hosting)
        #expect(outlines.count == 2)
        let child = try #require(outlines.first { $0 !== outline })
        #expect(isFirstResponder(child, in: window), "first responder: \(String(describing: window.firstResponder))")
        #expect(!isFirstResponder(outline, in: window))
        stack.back()
        settle(hosting)

        let after = try #require(firstOutlineView(in: hosting))
        #expect(after === outline)
        #expect(after.numberOfRows == expandedRows)
        #expect(isFirstResponder(outline, in: window), "first responder: \(String(describing: window.firstResponder))")
        try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        let url = Self.directory.appendingPathComponent("nested-back-light.png")
        try capture(hosting).write(to: url)
        print("snapshot: \(url.path)")
    }

    private func snapshot(_ stack: NestedPreviewStack, name: String, expandAll: Bool) throws {
        try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        for (suffix, appearanceName) in Self.appearances {
            let url = Self.directory.appendingPathComponent("\(name)-\(suffix).png")
            let png = try render(ArchivePreviewView(stack: stack), expandAll: expandAll,
                                 appearance: NSAppearance(named: appearanceName)!)
            try png.write(to: url)
            print("snapshot: \(url.path)")
            #expect(png.count > 1_024, "\(url.lastPathComponent) is \(png.count) bytes")
        }
    }

    private func render(_ view: ArchivePreviewView, expandAll: Bool, appearance: NSAppearance) throws -> Data {
        let (window, hosting) = host(view, appearance: appearance)
        defer { window.close() }
        // Table is AppKit-backed and populates its rows asynchronously.
        settle(hosting)
        if expandAll {
            // Same as Option-clicking the disclosure triangles.
            let outline = try #require(firstOutlineView(in: hosting))
            outline.expandItem(nil, expandChildren: true)
            settle(hosting)
        }
        return try capture(hosting)
    }

    private func host(_ view: ArchivePreviewView, appearance: NSAppearance) -> (NSWindow, NSView) {
        // The Quick Look panel supplies the backdrop in production; stand in for it here.
        let backdrop = view.background(Color(nsColor: .windowBackgroundColor))
        let size = NSSize(width: 640, height: 480)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = appearance
        let hosting = NSHostingView(rootView: backdrop)
        hosting.sizingOptions = []  // as in PreviewViewController
        hosting.frame = NSRect(origin: .zero, size: size)
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        window.display()
        return (window, hosting)
    }

    private func settle(_ hosting: NSView) {
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: .now + 0.3)
        hosting.layoutSubtreeIfNeeded()
    }

    private func capture(_ hosting: NSView) throws -> Data {
        hosting.layoutSubtreeIfNeeded()
        let rep = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        return try #require(rep.representation(using: .png, properties: [:]))
    }

    /// The table to focus after a push or Back: none while the new level loads, so the parent's lets go at once.
    @Test func focusFollowsTheTopLevel() async throws {
        let root = PreviewContent.listing(PreviewLoader.listing(for: SampleArchive()))
        let entry = ArchiveEntry(path: "docs/inner.zip", isDirectory: false, size: 1_000, compressedSize: nil,
                                 modificationDate: nil)
        let row = ArchiveNode(entry: entry, children: nil, totalSize: 1_000)
        let stack = NestedPreviewStack(rootURL: Self.rootURL, rootContent: root,
                                       extractor: SnapshotExtractor(mode: .copy(Self.innerFixture)))
        defer { stack.closeAll() }
        #expect(ArchivePreviewView.focusTarget(for: stack) == .root)
        let task = try #require(stack.open(row, from: nil))
        #expect(ArchivePreviewView.focusTarget(for: stack) == nil)
        await task.value
        let top = try #require(stack.topLevelID)
        #expect(ArchivePreviewView.focusTarget(for: stack) == .level(top))
        #expect(TableFocus(top) == .level(top) && TableFocus(nil) == .root)
        stack.back()
        #expect(ArchivePreviewView.focusTarget(for: stack) == .root)

        let failed = NestedPreviewStack(rootURL: Self.rootURL, rootContent: root,
                                        extractor: SnapshotExtractor(mode: .fail))
        defer { failed.closeAll() }
        await failed.open(row, from: nil)?.value
        #expect(failed.levels.last?.state == .failed)
        #expect(ArchivePreviewView.focusTarget(for: failed) == nil)
    }

    /// Whether `view` (or the field editor it hosts, or a view inside it) is the window's first responder.
    private func isFirstResponder(_ view: NSView, in window: NSWindow) -> Bool {
        guard let responder = window.firstResponder as? NSView else { return false }
        return responder === view || responder.isDescendant(of: view)
    }

    private func outlineViews(in view: NSView) -> [NSOutlineView] {
        if let outline = view as? NSOutlineView { return [outline] }
        return view.subviews.flatMap { outlineViews(in: $0) }
    }

    private func firstOutlineView(in view: NSView) -> NSOutlineView? {
        if let outline = view as? NSOutlineView { return outline }
        return view.subviews.lazy.compactMap { firstOutlineView(in: $0) }.first
    }
}
