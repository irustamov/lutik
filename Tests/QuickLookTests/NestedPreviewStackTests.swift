import Foundation
import Testing
import KernirCore

/// The corpus, located relative to this file (Tests/QuickLookTests -> repo root).
private func fixture(_ relativePath: String) -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures").appendingPathComponent(relativePath)
}

private let innerFixture = fixture("zip/one-file.zip")
private let rootURL = URL(fileURLWithPath: "/tmp/kernir-ql-nested-root.zip")

private func row(_ path: String, isDirectory: Bool = false) -> ArchiveNode {
    let entry = ArchiveEntry(path: path, isDirectory: isDirectory, size: isDirectory ? nil : 10,
                             compressedSize: nil, modificationDate: nil)
    return ArchiveNode(entry: entry, children: isDirectory ? [] : nil, totalSize: 10)
}

private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

private func fileSize(_ url: URL) throws -> Int64 {
    try #require((try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value)
}

/// Fake engine: copies `source` to the destination or throws `error` (after the copy, with `writesBeforeThrowing`).
/// Calls whose index is in `hold` wait for `release()` and then write anyway, ignoring cancellation (the worst case
/// for cleanup).
private actor FakeExtractor: InnerArchiveExtracting {
    struct Call: Sendable {
        let archive: URL
        let path: String
        let destination: URL
        let maxBytes: Int64
        let folderExisted: Bool
        var sawCancellation = false
    }

    private let source: URL
    private let error: (any Error)?
    private let writesBeforeThrowing: Bool
    /// Puts something other than a copy at the destination (a folder, a link) and returns normally.
    private let place: (@Sendable (URL) throws -> Void)?
    private let hold: Set<Int>
    private(set) var calls: [Call] = []
    private var gate: CheckedContinuation<Void, Never>?
    private var heldWaiters: [CheckedContinuation<Void, Never>] = []

    init(copying source: URL = innerFixture, hold: Set<Int> = []) {
        self.source = source
        self.error = nil
        self.writesBeforeThrowing = false
        self.place = nil
        self.hold = hold
    }

    init(placing place: @escaping @Sendable (URL) throws -> Void) {
        self.source = innerFixture
        self.error = nil
        self.writesBeforeThrowing = false
        self.place = place
        self.hold = []
    }

    init(throwing error: any Error, writesBeforeThrowing: Bool = false) {
        self.source = innerFixture
        self.error = error
        self.writesBeforeThrowing = writesBeforeThrowing
        self.place = nil
        self.hold = []
    }

    func extract(archive: URL, path: String, to destination: URL, maxBytes: Int64) async throws {
        let index = calls.count
        let folder = destination.deletingLastPathComponent()
        calls.append(Call(archive: archive, path: path, destination: destination, maxBytes: maxBytes,
                          folderExisted: FileManager.default.fileExists(atPath: folder.path)))
        if hold.contains(index) {
            await withCheckedContinuation { continuation in
                gate = continuation
                heldWaiters.forEach { $0.resume() }
                heldWaiters = []
            }
            calls[index].sawCancellation = Task.isCancelled
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        if let error {
            if writesBeforeThrowing { try FileManager.default.copyItem(at: source, to: destination) }
            throw error
        }
        if let place { return try place(destination) }
        try FileManager.default.copyItem(at: source, to: destination)
    }

    /// Returns once a call is waiting at the gate.
    func waitUntilHeld() async {
        if gate != nil { return }
        await withCheckedContinuation { heldWaiters.append($0) }
    }

    func release() {
        gate?.resume()
        gate = nil
    }
}

@MainActor
struct NestedPreviewStackTests {
    private func makeStack(_ extractor: FakeExtractor,
                           byteBudget: Int64 = NestedPreviewLimits.maxInnerBytes) -> NestedPreviewStack {
        NestedPreviewStack(rootURL: rootURL, rootContent: .tooLarge, extractor: extractor,
                           isArchive: { $0.name.hasSuffix(".zip") }, byteBudget: byteBudget)
    }

    @Test func limits() {
        #expect(NestedPreviewLimits.maxInnerBytes == 512 * 1024 * 1024)
        #expect(NestedPreviewLimits.maxDepth == 3)
    }

    @Test func openExtractsIntoItsOwnFolderAndLoads() async throws {
        let size = try fileSize(innerFixture)
        let extractor = FakeExtractor()
        let stack = makeStack(extractor)
        let task = try #require(stack.open(row("dir/inner.zip"), from: stack.topLevelID))
        #expect(stack.levels.map(\.state) == [.loading])
        await task.value

        let level = try #require(stack.levels.first)
        #expect(stack.levels.count == 1)
        #expect(level.title == "inner.zip")
        #expect(level.entryPath == "dir/inner.zip")
        #expect(level.file.lastPathComponent == "inner.zip")
        #expect(level.file.deletingLastPathComponent() == level.folder)
        #expect(level.folder.deletingLastPathComponent().lastPathComponent == "KernirQLNested")
        #expect(exists(level.file))
        guard case .loaded(.listing(let listing)) = level.state else {
            Issue.record("expected a listing, got \(level.state)"); return
        }
        #expect(listing.format == .zip)
        #expect(!listing.isEmpty)

        let call = try #require(await extractor.calls.first)
        #expect(call.archive == rootURL)
        #expect(call.path == "dir/inner.zip")
        #expect(call.destination == level.file)
        #expect(call.maxBytes == NestedPreviewLimits.maxInnerBytes)
        #expect(call.folderExisted)
        #expect(level.bytes == size)
    }

    @Test func depthIsCappedAndEachLevelOpensFromItsParent() async throws {
        let extractor = FakeExtractor()
        let stack = makeStack(extractor)
        for _ in 0..<NestedPreviewLimits.maxDepth {
            #expect(stack.canOpen(row("inner.zip"), from: stack.topLevelID))
            await stack.open(row("inner.zip"), from: stack.topLevelID)?.value
        }
        #expect(stack.levels.count == 3)
        #expect(!stack.canOpen(row("inner.zip"), from: stack.topLevelID))
        #expect(stack.open(row("inner.zip"), from: stack.topLevelID) == nil)
        #expect(stack.levels.count == 3)

        let calls = await extractor.calls
        #expect(calls.map(\.archive) == [rootURL, stack.levels[0].file, stack.levels[1].file])
        #expect(Set(stack.levels.map(\.folder)).count == 3)
    }

    /// A hidden parent's table can still get Return: its row must not open, or it would be extracted from the top
    /// level's archive, the wrong one.
    @Test func onlyRowsOfTheTopLevelOpen() async throws {
        let extractor = FakeExtractor()
        let stack = makeStack(extractor)
        #expect(stack.topLevelID == nil)
        await stack.open(row("inner.zip"), from: nil)?.value
        let first = try #require(stack.topLevelID)
        #expect(await extractor.calls.count == 1)

        #expect(!stack.canOpen(row("other.zip"), from: nil))
        #expect(stack.open(row("other.zip"), from: nil) == nil)
        #expect(!stack.canOpen(row("other.zip"), from: UUID()))
        #expect(stack.open(row("other.zip"), from: UUID()) == nil)
        #expect(stack.levels.count == 1)
        #expect(await extractor.calls.count == 1)

        #expect(stack.canOpen(row("other.zip"), from: first))
        await stack.open(row("other.zip"), from: first)?.value
        #expect(stack.levels.count == 2)
        #expect(!stack.canOpen(row("again.zip"), from: first))
        #expect(stack.open(row("again.zip"), from: first) == nil)
        #expect(await extractor.calls.map(\.path) == ["inner.zip", "other.zip"])

        stack.back()
        #expect(stack.topLevelID == first)
        #expect(stack.canOpen(row("again.zip"), from: first))
    }

    @Test func oneBudgetForTheWholeChain() async throws {
        let size = try fileSize(innerFixture)
        let extractor = FakeExtractor()
        let stack = makeStack(extractor, byteBudget: size + 10)
        await stack.open(row("inner.zip"), from: stack.topLevelID)?.value
        #expect(stack.remainingBytes == 10)
        #expect(stack.canOpen(row("inner.zip"), from: stack.topLevelID))
        await stack.open(row("inner.zip"), from: stack.topLevelID)?.value
        #expect(await extractor.calls.map(\.maxBytes) == [size + 10, 10])
    }

    /// Past the budget, "Archive too large to preview"; nothing is extracted.
    @Test func exhaustedBudgetShowsTooLargeWithoutExtracting() async throws {
        let size = try fileSize(innerFixture)
        let extractor = FakeExtractor()
        let stack = makeStack(extractor, byteBudget: size)
        await stack.open(row("inner.zip"), from: stack.topLevelID)?.value
        #expect(stack.remainingBytes == 0)
        #expect(stack.canOpen(row("next.zip"), from: stack.topLevelID))
        #expect(stack.open(row("next.zip"), from: stack.topLevelID) == nil)
        #expect(stack.levels.map(\.state).last == .loaded(.tooLarge))
        #expect(stack.levels.last?.title == "next.zip")
        let folder = try #require(stack.levels.last?.folder)
        #expect(!exists(folder))
        #expect(await extractor.calls.count == 1)
        stack.back()
        #expect(stack.levels.count == 1)
    }

    @Test func canOpenOnlyArchiveFiles() {
        let stack = makeStack(FakeExtractor())
        #expect(stack.canOpen(row("a/inner.zip"), from: stack.topLevelID))
        #expect(!stack.canOpen(row("a/notes.txt"), from: stack.topLevelID))
        #expect(!stack.canOpen(row("a/folder.zip", isDirectory: true), from: stack.topLevelID))
        #expect(stack.open(row("a/notes.txt"), from: stack.topLevelID) == nil)
        #expect(stack.levels.isEmpty)
    }

    /// The default predicate is ws3's `NestedArchive` rule, the app's too: packages and documents built on ZIP stay
    /// plain files, and a folder named like an archive is a folder.
    @Test func defaultPredicateOpensArchivesOnly() {
        let stack = NestedPreviewStack(rootURL: rootURL, rootContent: .tooLarge, extractor: FakeExtractor())
        #expect(stack.isDrillInEnabled)
        #expect(stack.canOpen(row("a/inner.zip"), from: stack.topLevelID))
        #expect(stack.canOpen(row("a/Inner.TAR.GZ"), from: stack.topLevelID))
        #expect(!stack.canOpen(row("a/report.docx"), from: stack.topLevelID))
        #expect(!stack.canOpen(row("a/lib.jar"), from: stack.topLevelID))
        #expect(!stack.canOpen(row("a/backup.zip", isDirectory: true), from: stack.topLevelID))
        #expect(!stack.canOpen(row("a/folder", isDirectory: true), from: stack.topLevelID))
        #expect(!stack.canOpen(row("a/notes.txt"), from: stack.topLevelID))
    }

    /// No extractor (the engine's isn't there yet): drill-in is off and no row opens.
    @Test func withoutAnExtractorNothingOpens() {
        let stack = NestedPreviewStack(rootURL: rootURL, rootContent: .tooLarge, extractor: nil)
        #expect(!stack.isDrillInEnabled)
        #expect(!stack.canOpen(row("a/inner.zip"), from: stack.topLevelID))
        #expect(stack.open(row("a/inner.zip"), from: stack.topLevelID) == nil)
        #expect(stack.levels.isEmpty)
    }

    /// Another process's orphan sweep goes by folder age, so opening a child makes the open levels young again.
    @Test func openingAChildTouchesTheOpenLevels() async throws {
        let stack = makeStack(FakeExtractor())
        await stack.open(row("inner.zip"), from: stack.topLevelID)?.value
        let parent = try #require(stack.levels.first?.folder)
        let old = Date(timeIntervalSinceNow: -2 * NestedPreviewStack.orphanAge)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: parent.path)
        let before = Date(timeIntervalSinceNow: -60)
        await stack.open(row("inner.zip"), from: stack.topLevelID)?.value
        #expect(stack.levels.count == 2)
        let modified = try #require(
            try FileManager.default.attributesOfItem(atPath: parent.path)[.modificationDate] as? Date)
        #expect(modified > before)
    }

    /// An idle preview's parent may have aged past the sweep; going back to it makes the open levels young again.
    @Test func backTouchesTheOpenLevels() async throws {
        let stack = makeStack(FakeExtractor())
        await stack.open(row("inner.zip"), from: stack.topLevelID)?.value
        await stack.open(row("inner.zip"), from: stack.topLevelID)?.value
        let parent = try #require(stack.levels.first?.folder)
        let old = Date(timeIntervalSinceNow: -2 * NestedPreviewStack.orphanAge)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: parent.path)
        let before = Date(timeIntervalSinceNow: -60)
        stack.back()
        #expect(stack.levels.count == 1)
        let modified = try #require(
            try FileManager.default.attributesOfItem(atPath: parent.path)[.modificationDate] as? Date)
        #expect(modified > before)
    }

    @Test func nothingOpensWhileLoading() async throws {
        let extractor = FakeExtractor(hold: [0])
        let stack = makeStack(extractor)
        let task = try #require(stack.open(row("inner.zip"), from: stack.topLevelID))
        await extractor.waitUntilHeld()
        #expect(stack.isLoading)
        #expect(!stack.canOpen(row("other.zip"), from: stack.topLevelID))
        #expect(stack.open(row("other.zip"), from: stack.topLevelID) == nil)
        await extractor.release()
        await task.value
        #expect(!stack.isLoading)
        #expect(stack.levels.count == 1)
        #expect(await extractor.calls.count == 1)
        #expect(stack.canOpen(row("other.zip"), from: stack.topLevelID))
    }

    @Test func backDeletesTheLevelFolder() async throws {
        let stack = makeStack(FakeExtractor())
        await stack.open(row("inner.zip"), from: stack.topLevelID)?.value
        await stack.open(row("inner.zip"), from: stack.topLevelID)?.value
        let folders = stack.levels.map(\.folder)
        #expect(folders.allSatisfy(exists))
        stack.back()
        #expect(stack.levels.count == 1)
        #expect(!exists(folders[1]))
        #expect(exists(folders[0]))
        stack.back()
        #expect(stack.levels.isEmpty)
        #expect(!exists(folders[0]))
        stack.back()  // at the root: nothing to pop
        #expect(stack.levels.isEmpty)
    }

    @Test func backWhileLoadingCancelsAndLeavesNothing() async throws {
        let extractor = FakeExtractor(hold: [0])
        let stack = makeStack(extractor)
        let task = try #require(stack.open(row("inner.zip"), from: stack.topLevelID))
        await extractor.waitUntilHeld()
        let folder = try #require(stack.levels.first?.folder)
        #expect(exists(folder))
        stack.back()
        #expect(stack.levels.isEmpty)
        #expect(!exists(folder))
        #expect(!stack.isLoading)

        await extractor.release()  // the fake writes anyway, recreating the folder
        await task.value
        #expect(stack.levels.isEmpty)
        #expect(!exists(folder))
        #expect(await extractor.calls.first?.sawCancellation == true)
    }

    /// One extraction at a time: a popped level's extraction still runs until it notices the cancellation, and
    /// nothing else opens until it has ended.
    @Test func cancelledTaskNeverPushesAStaleLevel() async throws {
        let extractor = FakeExtractor(hold: [0])
        let stack = makeStack(extractor)
        let stale = try #require(stack.open(row("first.zip"), from: stack.topLevelID))
        await extractor.waitUntilHeld()
        let staleFolder = try #require(stack.levels.first?.folder)
        stack.back()
        #expect(!stack.isLoading)
        #expect(!stack.canOpen(row("second.zip"), from: stack.topLevelID))
        #expect(stack.open(row("second.zip"), from: stack.topLevelID) == nil)
        #expect(stack.levels.isEmpty)

        await extractor.release()
        await stale.value
        #expect(stack.levels.isEmpty)
        #expect(!exists(staleFolder))

        #expect(stack.canOpen(row("second.zip"), from: stack.topLevelID))
        await stack.open(row("second.zip"), from: stack.topLevelID)?.value
        let current = try #require(stack.levels.first)
        #expect(stack.levels.count == 1)
        #expect(current.title == "second.zip")
        #expect(exists(current.file))
        #expect(await extractor.calls.map(\.path) == ["first.zip", "second.zip"])
    }

    @Test func closeAllDeletesEveryLevel() async throws {
        let stack = makeStack(FakeExtractor())
        await stack.open(row("inner.zip"), from: stack.topLevelID)?.value
        await stack.open(row("inner.zip"), from: stack.topLevelID)?.value
        let folders = stack.levels.map(\.folder)
        stack.closeAll()
        #expect(stack.levels.isEmpty)
        #expect(!folders.contains(where: exists))
    }

    @Test func closeAllWhileLoadingCancels() async throws {
        let extractor = FakeExtractor(hold: [1])
        let stack = makeStack(extractor)
        await stack.open(row("inner.zip"), from: stack.topLevelID)?.value
        let task = try #require(stack.open(row("inner.zip"), from: stack.topLevelID))
        await extractor.waitUntilHeld()
        let folders = stack.levels.map(\.folder)
        #expect(folders.count == 2)
        stack.closeAll()
        #expect(stack.levels.isEmpty)
        #expect(!folders.contains(where: exists))
        // One extraction at a time: nothing opens until the cancelled one has ended.
        #expect(!stack.canOpen(row("inner.zip"), from: stack.topLevelID))
        await extractor.release()
        await task.value
        #expect(stack.levels.isEmpty)
        #expect(!folders.contains(where: exists))
        #expect(await extractor.calls.last?.sawCancellation == true)
        #expect(stack.canOpen(row("inner.zip"), from: stack.topLevelID))
    }

    @Test func deinitDeletesEveryLevel() async throws {
        var stack: NestedPreviewStack? = makeStack(FakeExtractor())
        await stack?.open(row("inner.zip"), from: stack?.topLevelID)?.value
        await stack?.open(row("inner.zip"), from: stack?.topLevelID)?.value
        let folders = stack?.levels.map(\.folder) ?? []
        #expect(folders.count == 2)
        #expect(folders.allSatisfy(exists))
        stack = nil
        #expect(!folders.contains(where: exists))
    }

    @Test func deinitWhileLoadingCancelsAndLeavesNothing() async throws {
        let extractor = FakeExtractor(hold: [0])
        var stack: NestedPreviewStack? = makeStack(extractor)
        let task = try #require(stack?.open(row("inner.zip"), from: stack?.topLevelID))
        await extractor.waitUntilHeld()
        let folder = try #require(stack?.levels.first?.folder)
        stack = nil
        #expect(!exists(folder))
        await extractor.release()
        await task.value
        #expect(!exists(folder))
        #expect(await extractor.calls.first?.sawCancellation == true)
    }

    @Test(arguments: [ArchiveNestingError.Limit.entryCount, .totalPathBytes, .folderBytes, .ancestorWork,
                      .extractedBytes])
    func budgetErrorShowsTooLarge(limit: ArchiveNestingError.Limit) async throws {
        let stack = makeStack(FakeExtractor(throwing: ArchiveNestingError(limit: limit)))
        await stack.open(row("inner.zip"), from: stack.topLevelID)?.value
        #expect(stack.levels.map(\.state) == [.loaded(.tooLarge)])
    }

    /// Too little free space to extract the inner archive: its own placeholder, not the generic failure.
    @Test func spaceErrorShowsNotEnoughSpace() async throws {
        let stack = makeStack(FakeExtractor(throwing: ArchiveSpaceError(needed: 5_000_000_000,
                                                                        available: 1_000_000_000)))
        await stack.open(row("inner.zip"), from: stack.topLevelID)?.value
        #expect(stack.levels.map(\.state) == [.loaded(.notEnoughSpace(shortfall: 4_000_000_000))])
        #expect(stack.levels.map(\.bytes) == [0])
    }

    @Test func passwordErrorsShowPasswordProtected() async throws {
        let a = makeStack(FakeExtractor(throwing: ArchiveError.passwordRequired))
        await a.open(row("inner.zip"), from: a.topLevelID)?.value
        #expect(a.levels.map(\.state) == [.loaded(.passwordProtected(nil))])
        let b = makeStack(FakeExtractor(throwing: ArchiveError.unsupportedEncryption(.sevenZip)))
        await b.open(row("inner.zip"), from: b.topLevelID)?.value
        #expect(b.levels.map(\.state) == [.loaded(.passwordProtected(.sevenZip))])
        // A file left at the destination (the engine deletes it) is not where the format comes from.
        let c = makeStack(FakeExtractor(throwing: ArchiveError.passwordRequired, writesBeforeThrowing: true))
        await c.open(row("inner.zip"), from: c.topLevelID)?.value
        #expect(c.levels.map(\.state) == [.loaded(.passwordProtected(nil))])
    }

    @Test func otherErrorsFail() async throws {
        let a = makeStack(FakeExtractor(throwing: ArchiveError.corrupted("x")))
        await a.open(row("inner.zip"), from: a.topLevelID)?.value
        #expect(a.levels.map(\.state) == [.failed])
        let b = makeStack(FakeExtractor(throwing: ArchiveNestingError(limit: .depth)))
        await b.open(row("inner.zip"), from: b.topLevelID)?.value
        #expect(b.levels.map(\.state) == [.failed])
        b.back()
        #expect(b.levels.isEmpty)
    }

    /// Only a regular file is listed and counted against the budget: a folder or a link at the destination (even one
    /// to a real archive) fails the level and costs nothing.
    @Test func nonRegularResultFailsAndCountsNothing() async throws {
        let folder = makeStack(FakeExtractor(placing: { destination in
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
            try Data(count: 4_096).write(to: destination.appendingPathComponent("filler"))
        }))
        await folder.open(row("inner.zip"), from: folder.topLevelID)?.value
        #expect(folder.levels.map(\.state) == [.failed])
        #expect(folder.levels.map(\.bytes) == [0])
        #expect(folder.remainingBytes == NestedPreviewLimits.maxInnerBytes)

        let link = makeStack(FakeExtractor(placing: { destination in
            try FileManager.default.createSymbolicLink(at: destination, withDestinationURL: innerFixture)
        }))
        await link.open(row("inner.zip"), from: link.topLevelID)?.value
        #expect(link.levels.map(\.state) == [.failed])
        #expect(link.levels.map(\.bytes) == [0])
        #expect(link.remainingBytes == NestedPreviewLimits.maxInnerBytes)
        // Back still deletes the folder, the link and all.
        let levelFolder = try #require(link.levels.first?.folder)
        link.back()
        #expect(!exists(levelFolder))
        #expect(exists(innerFixture))
    }

    // MARK: - Orphan sweep

    @Test func sweepRemovesOnlyOldLevelFoldersInTheRoot() throws {
        let fileManager = FileManager.default
        let base = fileManager.temporaryDirectory.appendingPathComponent("KernirQLNestedSweepTest-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: base) }
        let root = base.appendingPathComponent("root")
        let outside = base.appendingPathComponent("outside")
        let now = Date()
        let old = now.addingTimeInterval(-2 * 60 * 60)

        func folder(_ url: URL, modified: Date) throws -> URL {
            try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: url.appendingPathComponent("inner.zip"))
            try fileManager.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
            return url
        }
        let orphan = try folder(root.appendingPathComponent(UUID().uuidString), modified: old)
        let live = try folder(root.appendingPathComponent(UUID().uuidString), modified: now)
        let notALevel = try folder(root.appendingPathComponent("keep"), modified: old)
        let target = try folder(outside, modified: old)
        let link = root.appendingPathComponent(UUID().uuidString)
        try fileManager.createSymbolicLink(at: link, withDestinationURL: target)

        NestedPreviewStack.sweepOrphans(in: root, olderThan: 60 * 60, now: now)

        #expect(!exists(orphan))
        #expect(exists(live.appendingPathComponent("inner.zip")))
        #expect(exists(notALevel))
        #expect((try? fileManager.destinationOfSymbolicLink(atPath: link.path)) != nil)
        #expect(exists(target.appendingPathComponent("inner.zip")))
        #expect(exists(root))
    }

    @Test func sweepOfAMissingRootDoesNothing() {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("KernirQLNestedNone-\(UUID().uuidString)")
        NestedPreviewStack.sweepOrphans(in: root, olderThan: 0)
        #expect(!exists(root))
    }

    // MARK: - Leaf name

    @Test(arguments: [
        ("dir/inner.zip", "inner.zip"),
        ("a.zip.gz/a.zip", "a.zip"),
        ("inner.tar.gz", "inner.tar.gz"),
        ("dir/sub/", "sub"),
        ("in\u{0}ner.zip", "inner.zip"),
        ("dir/..", "archive"),
        ("dir/.", "archive"),
        ("..", "archive"),
        ("", "archive"),
        ("/", "archive"),
        ("\u{0}", "archive"),
        (".\u{0}.", "archive"),
        ("a/\u{301}b.zip", "\u{301}b.zip"),
    ])
    func leafName(path: String, expected: String) {
        #expect(NestedPreviewStack.leafName(for: path) == expected)
    }

    @Test func longLeafNameKeepsItsExtension() {
        let name = NestedPreviewStack.leafName(for: "dir/" + String(repeating: "é", count: 300) + ".zip")
        #expect(name.utf8.count <= 255)
        #expect(name.hasSuffix(".zip"))
        #expect(name.hasPrefix("éé"))
        #expect(name.utf8.count >= 250)
    }

    @Test func longExtensionFallsBack() {
        let ext = String(repeating: "x", count: 300)
        #expect(NestedPreviewStack.leafName(for: "a." + ext) == "archive")
        let shortExtLongStem = NestedPreviewStack.leafName(for: String(repeating: "a", count: 400) + ".7z")
        #expect(shortExtLongStem.utf8.count == 255)
        #expect(shortExtLongStem.hasSuffix(".7z"))
    }

    @Test func titleIsTheEntryName() async throws {
        let stack = makeStack(FakeExtractor())
        await stack.open(row("dir/in\u{0}ner.zip"), from: stack.topLevelID)?.value
        let level = try #require(stack.levels.first)
        #expect(level.title == "in\u{0}ner.zip")
        #expect(level.file.lastPathComponent == "inner.zip")
    }
}

/// The iOS preview's NavigationStack path (#6): a row's link pushes a level, Back and swipe back pop it.
@MainActor
struct NestedPreviewNavigationTests {
    private func makeStack(_ extractor: FakeExtractor?,
                           byteBudget: Int64 = NestedPreviewLimits.maxInnerBytes) -> NestedPreviewStack {
        NestedPreviewStack(rootURL: rootURL, rootContent: .tooLarge, extractor: extractor,
                           isArchive: { $0.name.hasSuffix(".zip") }, byteBudget: byteBudget)
    }

    /// Opens `paths` one below the other through the path, each loaded.
    private func push(_ paths: [String], on stack: NestedPreviewStack) async throws {
        for path in paths {
            let route = try #require(stack.route(for: row(path), from: stack.topLevelID))
            await stack.navigate(to: stack.navigationPath + [route])?.value
        }
    }

    /// `path` was refused: nothing opened or popped, and the revision was bumped so the NavigationStack re-reads the
    /// path (dropping what it pushed).
    private func expectRefused(_ path: [NestedPreviewRoute], on stack: NestedPreviewStack,
                               sourceLocation: SourceLocation = #_sourceLocation) {
        let levels = stack.levels
        let navigationPath = stack.navigationPath
        let revision = stack.pathRevision
        #expect(stack.navigate(to: path) == nil, sourceLocation: sourceLocation)
        #expect(stack.levels == levels, sourceLocation: sourceLocation)
        #expect(stack.navigationPath == navigationPath, sourceLocation: sourceLocation)
        #expect(stack.pathRevision == revision + 1, sourceLocation: sourceLocation)
    }

    /// Drill-in off (the engine's extractor isn't there yet): no row links anywhere, the path stays empty.
    @Test func withoutAnExtractorNoRowLinks() {
        let stack = makeStack(nil)
        #expect(stack.route(for: row("a/inner.zip"), from: nil) == nil)
        #expect(!stack.opens(row("a/inner.zip"), from: nil))
        #expect(stack.navigate(to: [.open(row("a/inner.zip"), from: nil)]) == nil)
        #expect(stack.levels.isEmpty)
        #expect(stack.navigationPath.isEmpty)
    }

    @Test func onlyArchiveFilesLink() {
        let stack = makeStack(FakeExtractor())
        #expect(stack.route(for: row("a/inner.zip"), from: nil) == .open(row("a/inner.zip"), from: nil))
        #expect(stack.route(for: row("a/notes.txt"), from: nil) == nil)
        #expect(stack.route(for: row("a/folder.zip", isDirectory: true), from: nil) == nil)
        #expect(stack.route(for: row("a/inner.zip"), from: UUID()) == nil)
    }

    @Test func linkPushesALoadingLevelThatLoads() async throws {
        let extractor = FakeExtractor()
        let stack = makeStack(extractor)
        let route = try #require(stack.route(for: row("dir/inner.zip"), from: nil))
        let task = try #require(stack.navigate(to: stack.navigationPath + [route]))
        let level = try #require(stack.levels.first)
        #expect(stack.levels.count == 1)
        #expect(level.state == .loading)
        #expect(level.title == "inner.zip")
        #expect(level.route == route)
        // The pushed value stays in the path as it was, never replaced by another one.
        #expect(stack.navigationPath == [route])
        #expect(stack.pathRevision == 0)
        #expect(stack.isBusy)
        await task.value
        #expect(stack.navigationPath == [route])

        guard case .loaded(.listing(let listing)) = stack.levels.first?.state else {
            Issue.record("expected a listing, got \(String(describing: stack.levels.first?.state))"); return
        }
        #expect(!listing.isEmpty)
        #expect(!stack.isBusy)
        #expect(await extractor.calls.map(\.path) == ["dir/inner.zip"])
    }

    /// Back (or swipe back) while the level extracts: the extraction is cancelled and its folder is gone, even though
    /// the fake writes after the cancel.
    @Test func popWhileLoadingCancelsAndCleansUp() async throws {
        let extractor = FakeExtractor(hold: [0])
        let stack = makeStack(extractor)
        let route = try #require(stack.route(for: row("inner.zip"), from: nil))
        let task = try #require(stack.navigate(to: [route]))
        await extractor.waitUntilHeld()
        let folder = try #require(stack.levels.first?.folder)
        #expect(exists(folder))

        #expect(stack.navigate(to: []) == nil)
        #expect(stack.levels.isEmpty)
        #expect(stack.navigationPath.isEmpty)
        #expect(!exists(folder))
        // The root's links stay but are disabled until the cancelled extraction has ended.
        #expect(stack.route(for: row("other.zip"), from: nil) != nil)
        #expect(stack.isBusy)

        await extractor.release()
        await task.value
        #expect(await extractor.calls.first?.sawCancellation == true)
        #expect(!exists(folder))
        #expect(!stack.isBusy)
        #expect(stack.levels.isEmpty)
    }

    /// Popping to the root from two levels deep (a long press on Back) pops both, deleting both folders.
    @Test func popToRootDeletesEveryLevel() async throws {
        let stack = makeStack(FakeExtractor())
        await stack.navigate(to: [.open(row("inner.zip"), from: nil)])?.value
        let first = try #require(stack.topLevelID)
        await stack.navigate(to: stack.navigationPath + [.open(row("deeper.zip"), from: first)])?.value
        #expect(stack.levels.count == 2)
        let folders = stack.levels.map(\.folder)
        #expect(folders.allSatisfy(exists))

        let revision = stack.pathRevision
        stack.navigate(to: Array(stack.navigationPath.prefix(1)))
        #expect(stack.pathRevision == revision)
        #expect(stack.levels.map(\.id) == [first])
        #expect(exists(folders[0]))
        #expect(!exists(folders[1]))

        stack.navigate(to: [])
        #expect(stack.levels.isEmpty)
        #expect(!folders.contains(where: exists))
    }

    /// Rows of the last level don't link; a parent's links stay (only the top level's rows open, though).
    @Test func depthCapRemovesTheLinks() async throws {
        let stack = makeStack(FakeExtractor())
        for _ in 0..<NestedPreviewLimits.maxDepth {
            let route = try #require(stack.route(for: row("inner.zip"), from: stack.topLevelID))
            await stack.navigate(to: stack.navigationPath + [route])?.value
        }
        #expect(stack.levels.count == NestedPreviewLimits.maxDepth)
        #expect(stack.route(for: row("inner.zip"), from: stack.topLevelID) == nil)
        #expect(stack.navigate(to: stack.navigationPath + [.open(row("inner.zip"), from: stack.topLevelID)]) == nil)
        #expect(stack.levels.count == NestedPreviewLimits.maxDepth)

        let parent = stack.levels[0].id
        #expect(stack.route(for: row("inner.zip"), from: parent) != nil)
        #expect(!stack.canOpen(row("inner.zip"), from: parent))
    }

    /// Back pops a level before its screen slides out: the outgoing listing still links its archive rows (they keep
    /// their chevrons), by the level's own depth rather than its place in the stack. At the cap they never link.
    @Test func poppedLevelKeepsItsLinks() async throws {
        let stack = makeStack(FakeExtractor())
        #expect(stack.route(for: row("inner.zip"), in: nil) == .open(row("inner.zip"), from: nil))
        try await push(["a.zip"], on: stack)
        let level = try #require(stack.levels.first)
        #expect(level.depth == 1)
        let route = NestedPreviewRoute.open(row("inner.zip"), from: level.id)
        #expect(stack.route(for: row("inner.zip"), in: level) == route)
        #expect(stack.route(for: row("notes.txt"), in: level) == nil)

        stack.navigate(to: [])
        #expect(stack.levels.isEmpty)
        #expect(stack.route(for: row("inner.zip"), from: level.id) == nil)
        #expect(stack.route(for: row("inner.zip"), in: level) == route)
        // Its link opens nothing: the level is gone.
        expectRefused([route], on: stack)

        for _ in 0..<NestedPreviewLimits.maxDepth {
            let next = try #require(stack.route(for: row("inner.zip"), from: stack.topLevelID))
            await stack.navigate(to: stack.navigationPath + [next])?.value
        }
        let deepest = try #require(stack.levels.last)
        #expect(deepest.depth == NestedPreviewLimits.maxDepth)
        stack.navigate(to: Array(stack.navigationPath.dropLast()))
        #expect(stack.route(for: row("inner.zip"), in: deepest) == nil)
    }

    /// The outgoing screen of a popped level matches its own level only: reopening the same row while the pop still
    /// animates pushes a new level with the same route, which the outgoing screen must not take for its own.
    @Test func outgoingScreenMatchesItsLevelByID() async throws {
        let stack = makeStack(FakeExtractor())
        let route = NestedPreviewRoute.open(row("a.zip"), from: nil)
        await stack.navigate(to: [route])?.value
        let first = try #require(stack.levels.first)
        #expect(stack.level(for: route, seen: nil) == first)
        #expect(stack.level(for: route, seen: first.id) == first)

        stack.navigate(to: [])
        #expect(stack.level(for: route, seen: first.id) == nil)
        let task = try #require(stack.navigate(to: [route]))
        let second = try #require(stack.levels.first)
        #expect(second.id != first.id)
        #expect(second.route == route)
        #expect(stack.level(for: route, seen: first.id) == nil)
        #expect(stack.level(for: route, seen: nil) == second)
        #expect(stack.level(for: route, seen: second.id) == second)
        await task.value
    }

    /// A second link tapped while a level loads (or the same one twice, before the disable renders): refused.
    @Test func openWhileBusyIsRefused() async throws {
        let extractor = FakeExtractor(hold: [0])
        let stack = makeStack(extractor)
        let task = try #require(stack.navigate(to: [.open(row("a.zip"), from: nil)]))
        await extractor.waitUntilHeld()
        let top = try #require(stack.topLevelID)
        expectRefused(stack.navigationPath + [.open(row("b.zip"), from: top)], on: stack)
        await extractor.release()
        await task.value
        #expect(await extractor.calls.count == 1)
    }

    /// The double tap: the link appends its root route again on top of the level it just pushed.
    @Test func doubleTapIsRefused() async throws {
        let extractor = FakeExtractor(hold: [0])
        let stack = makeStack(extractor)
        let route = NestedPreviewRoute.open(row("a.zip"), from: nil)
        let task = try #require(stack.navigate(to: [route]))
        await extractor.waitUntilHeld()
        expectRefused([route, route], on: stack)
        expectRefused([route, .open(row("x.zip"), from: nil)], on: stack)
        await extractor.release()
        await task.value
        #expect(stack.levels.count == 1)
        #expect(await extractor.calls.count == 1)
    }

    /// A link of a level below the top one (its listing is still in the NavigationStack) opens nothing.
    @Test func openFromALevelBelowTheTopIsRefused() async throws {
        let stack = makeStack(FakeExtractor())
        try await push(["a.zip", "b.zip"], on: stack)
        #expect(!stack.isBusy)
        expectRefused(stack.navigationPath + [.open(row("c.zip"), from: stack.levels[0].id)], on: stack)
        expectRefused(stack.navigationPath + [.open(row("c.zip"), from: nil)], on: stack)
        #expect(stack.levels.map(\.title) == ["a.zip", "b.zip"])
    }

    /// Two routes in one set (never a single link's tap): nothing opens.
    @Test func twoOpensInOneSetAreRefused() async throws {
        let extractor = FakeExtractor()
        let stack = makeStack(extractor)
        expectRefused([.open(row("a.zip"), from: nil), .open(row("b.zip"), from: nil)], on: stack)
        #expect(stack.levels.isEmpty)
        #expect(await extractor.calls.isEmpty)
    }

    /// An unknown route that isn't a row's link: nothing opens, the path is re-read.
    @Test func unknownRouteIsRefused() async throws {
        let stack = makeStack(FakeExtractor())
        try await push(["a.zip"], on: stack)
        expectRefused(stack.navigationPath + [.open(row("notes.txt"), from: stack.topLevelID)], on: stack)
        expectRefused(stack.navigationPath + [.open(row("b.zip"), from: UUID())], on: stack)
    }

    /// Past the chain's budget the link still pushes, a level showing "too large": the path ends with its route.
    @Test func pushWithTheBudgetSpentShowsTooLarge() async throws {
        let size = try fileSize(innerFixture)
        let extractor = FakeExtractor()
        let stack = makeStack(extractor, byteBudget: size)
        try await push(["a.zip"], on: stack)
        #expect(stack.remainingBytes == 0)
        let route = try #require(stack.route(for: row("b.zip"), from: stack.topLevelID))
        #expect(stack.navigate(to: stack.navigationPath + [route]) == nil)
        #expect(stack.levels.count == 2)
        #expect(stack.levels.last?.state == .loaded(.tooLarge))
        #expect(stack.navigationPath.last == route)
        #expect(stack.pathRevision == 0)
        #expect(await extractor.calls.count == 1)
    }

    /// One set that drops the top level and adds another route in its place pops, then opens.
    @Test func popAndOpenInOneSet() async throws {
        let extractor = FakeExtractor()
        let stack = makeStack(extractor)
        try await push(["a.zip", "b.zip"], on: stack)
        let first = try #require(stack.levels.first)
        let folder = try #require(stack.levels.last?.folder)
        let route = NestedPreviewRoute.open(row("c.zip"), from: first.id)
        let task = try #require(stack.navigate(to: [first.route, route]))
        #expect(!exists(folder))
        #expect(stack.levels.map(\.title) == ["a.zip", "c.zip"])
        #expect(stack.navigationPath == [first.route, route])
        await task.value
        #expect(stack.levels.last?.state != .loading)
        #expect(stack.pathRevision == 0)
        #expect(await extractor.calls.map(\.path) == ["a.zip", "b.zip", "c.zip"])
    }

    /// Popping a level that still loads and opening another in the same set: the pop happens, the open is refused
    /// until the cancelled extraction ends.
    @Test func popWhileLoadingAndOpenInOneSet() async throws {
        let extractor = FakeExtractor(hold: [0])
        let stack = makeStack(extractor)
        let task = try #require(stack.navigate(to: [.open(row("a.zip"), from: nil)]))
        await extractor.waitUntilHeld()
        let revision = stack.pathRevision
        #expect(stack.navigate(to: [.open(row("b.zip"), from: nil)]) == nil)
        #expect(stack.levels.isEmpty)
        #expect(stack.navigationPath.isEmpty)
        #expect(stack.pathRevision == revision + 1)
        await extractor.release()
        await task.value
    }
}
