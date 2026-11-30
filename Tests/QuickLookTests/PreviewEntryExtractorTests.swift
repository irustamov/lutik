import Darwin
import Foundation
import KernirCore
import os
import Testing

/// The corpus, located relative to this file (Tests/QuickLookTests -> repo root).
private func fixture(_ relativePath: String) -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures").appendingPathComponent(relativePath)
}

private struct NoListing: Error {}

private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

/// Every node of `nodes` and below, depth first.
private func flatten(_ nodes: [ArchiveNode]) -> [ArchiveNode] {
    nodes.flatMap { [$0] + flatten($0.children ?? []) }
}

/// A time limit and a disk watchdog for the crafted-size tests. `body` runs in a task of its own that is cancelled
/// past `timeout`, or as soon as the watched folders (the test's own, plus every level folder under
/// `NestedPreviewStack.temporaryRoot`) have grown by more than `maxGrowth` bytes since the start; the temporary
/// volume's free space is a coarse backstop (`maxVolumeDrop`, larger, as other processes write there too). If the
/// body still runs `grace` after a trip, the process aborts. The engine runs in this process (no helper processes),
/// so that stops every writer.
private enum DiskGuard {
    private struct Watch: Sendable {
        var trippedAt: ContinuousClock.Instant?
        var reason = ""
    }

    /// `guarded`, recording the trip reason as an issue (whether or not the body then threw) and rethrowing.
    static func run<T: Sendable>(watching folders: [URL], timeout: Duration = .seconds(60),
                                 maxGrowth: Int64 = 1 << 30, maxVolumeDrop: Int64 = 8 << 30,
                                 grace: Duration = .seconds(10),
                                 _ body: @escaping @MainActor @Sendable () async throws -> T) async throws -> T {
        let (result, tripped) = try await guarded(watching: folders, timeout: timeout, maxGrowth: maxGrowth,
                                                  maxVolumeDrop: maxVolumeDrop, grace: grace, body)
        if let tripped { Issue.record("DiskGuard tripped: \(tripped)") }
        return try result.get()
    }

    /// Runs `body` under the guard: its result, and why the guard tripped (nil if it did not).
    static func guarded<T: Sendable>(watching folders: [URL], timeout: Duration = .seconds(60),
                                     maxGrowth: Int64 = 1 << 30, maxVolumeDrop: Int64 = 8 << 30,
                                     grace: Duration = .seconds(10),
                                     _ body: @escaping @MainActor @Sendable () async throws -> T)
        async throws -> (result: Result<T, any Error>, tripped: String?) {
        let folders = folders + [NestedPreviewStack.temporaryRoot]
        let volume = FileManager.default.temporaryDirectory.path
        let startFree = try #require(freeBytes(volume))
        let startSize = folders.reduce(0) { $0 + treeBytes($1) }
        let start = ContinuousClock.now
        let work = Task { @MainActor in try await body() }
        let watch = OSAllocatedUnfairLock(initialState: Watch())
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
        timer.schedule(deadline: .now(), repeating: .milliseconds(50))
        timer.setEventHandler {
            let now = ContinuousClock.now
            let growth = folders.reduce(0) { $0 + treeBytes($1) } - startSize
            let drop = startFree - (freeBytes(volume) ?? 0)
            let state = watch.withLock { watch -> Watch in
                if watch.trippedAt == nil {
                    if now - start > timeout {
                        watch.trippedAt = now
                        watch.reason = "timeout \(timeout)"
                    } else if growth > maxGrowth {
                        watch.trippedAt = now
                        watch.reason = "the watched folders grew by \(growth) bytes"
                    } else if drop > maxVolumeDrop {
                        watch.trippedAt = now
                        watch.reason = "free space dropped by \(drop) bytes"
                    }
                }
                return watch
            }
            guard let trippedAt = state.trippedAt else { return }
            work.cancel()
            if now - trippedAt > grace { fatalError("DiskGuard: \(state.reason); the work ignored cancellation") }
        }
        timer.resume()
        defer { timer.cancel() }
        let result: Result<T, any Error>
        do {
            result = .success(try await withTaskCancellationHandler { try await work.value }
                              onCancel: { work.cancel() })
        } catch {
            result = .failure(error)
        }
        return (result, watch.withLock { $0.trippedAt == nil ? nil : $0.reason })
    }

    static func freeBytes(_ path: String) -> Int64? {
        var stats = statfs()
        guard statfs(path, &stats) == 0 else { return nil }
        return Int64(stats.f_bavail) * Int64(stats.f_bsize)
    }

    /// The bytes of the files at and below `url` (the larger of logical and allocated size; hidden files included,
    /// links not followed); 0 when nothing is there.
    static func treeBytes(_ url: URL) -> Int64 {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .totalFileAllocatedSizeKey, .isRegularFileKey]
        guard let items = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys),
                                                         errorHandler: { _, _ in true }) else { return 0 }
        var total: Int64 = 0
        while let item = items.nextObject() as? URL {
            guard let values = try? item.resourceValues(forKeys: keys), values.isRegularFile == true else { continue }
            total += Int64(max(values.fileSize ?? 0, values.totalFileAllocatedSize ?? 0))
        }
        return total
    }
}

/// The real extractor (`Archive.extractEntryForPreview`) under `NestedPreviewStack`, on the `nested` fixtures and on
/// over-cap inner archives crafted here (kept small by giving the stack a small budget).
@MainActor
@Suite(.timeLimit(.minutes(2)))
struct PreviewEntryExtractorTests {
    private func makeStack(_ url: URL, byteBudget: Int64 = NestedPreviewLimits.maxInnerBytes) async throws
        -> NestedPreviewStack {
        NestedPreviewStack(rootURL: url, rootContent: try await PreviewLoader.load(url),
                           extractor: PreviewEntryExtractor(), byteBudget: byteBudget)
    }

    /// The top level's content (the root's while no level is open); nil while it loads or after a failure.
    private func topContent(_ stack: NestedPreviewStack) -> PreviewContent? {
        guard let top = stack.levels.last else { return stack.rootContent }
        if case .loaded(let content) = top.state { return content }
        return nil
    }

    private func paths(_ content: PreviewContent?) -> Set<String> {
        guard case .listing(let listing) = content else { return [] }
        return Set(flatten(listing.nodes).map(\.entry.path))
    }

    /// Opens the row at `path` of the top level, as a click does, and waits for it. The stack's task is unstructured,
    /// so a cancellation of the caller (a DiskGuard trip) is forwarded to it, which stops the engine; the stack is
    /// then closed (every level folder deleted) and `CancellationError` thrown.
    @discardableResult
    private func open(_ path: String, in stack: NestedPreviewStack) async throws -> NestedPreviewStack.Level {
        guard case .listing(let listing) = topContent(stack) else { throw NoListing() }
        let row = try #require(flatten(listing.nodes).first { $0.entry.path == path })
        try #require(stack.canOpen(row, from: stack.topLevelID))
        let task = stack.open(row, from: stack.topLevelID)
        await withTaskCancellationHandler { await task?.value } onCancel: { task?.cancel() }
        if Task.isCancelled {
            stack.closeAll()
            throw CancellationError()
        }
        return try #require(stack.levels.last)
    }

    // MARK: - Fixtures

    @Test func zipInZipOpensThreeLevels() async throws {
        let stack = try await makeStack(fixture("nested/zip-in-zip.zip"))
        let inner = try await open("archives/inner.zip", in: stack)
        #expect(inner.title == "inner.zip")
        #expect(paths(topContent(stack)).isSuperset(of: ["hello.txt", "docs/readme.md", "docs/notes.txt",
                                                         "deeper/level3.zip"]))
        #expect(inner.bytes == 843)
        #expect(exists(inner.file))

        let level3 = try await open("deeper/level3.zip", in: stack)
        #expect(paths(topContent(stack)).contains("deepest.txt"))
        #expect(level3.bytes == 135)
        #expect(stack.remainingBytes == NestedPreviewLimits.maxInnerBytes - 843 - 135)

        stack.back()
        stack.back()
        #expect(stack.levels.isEmpty)
        #expect(!exists(inner.folder))
        #expect(!exists(level3.folder))
    }

    @Test func tgzIn7zOpens() async throws {
        let stack = try await makeStack(fixture("nested/tgz-in-7z.7z"))
        let level = try await open("src.tgz", in: stack)
        guard case .loaded(.listing(let listing)) = level.state else {
            Issue.record("expected a listing, got \(level.state)"); return
        }
        #expect(listing.format == .tarGzip)
        #expect(paths(topContent(stack)).isSuperset(of: ["src/main.swift", "src/data.txt"]))
        #expect(level.bytes == 265)
    }

    /// A zip.gz is read as a streamed zip, where the engine can't skip a folder entry without decoding an unknown
    /// amount: every inner archive after one (here deeper/ comes before deeper/level3.zip) is "too large".
    @Test func zipGzInnerArchiveAfterAFolderIsTooLarge() async throws {
        let stack = try await makeStack(fixture("nested/inner.zip.gz"))
        #expect(paths(stack.rootContent).contains("deeper/level3.zip"))
        let level = try await open("deeper/level3.zip", in: stack)
        #expect(level.state == .loaded(.tooLarge))
        #expect(level.bytes == 0)
        #expect(!exists(level.file))
        #expect(stack.remainingBytes == NestedPreviewLimits.maxInnerBytes)
    }

    /// The outer zip is plain, so secret/inner.zip extracts; its AES entries list without the password (Quick Look
    /// asks for none). Its own inner archive can't be decrypted: password-protected.
    @Test func encryptedInnerListsAndItsEntriesArePasswordProtected() async throws {
        let stack = try await makeStack(fixture("nested/encrypted-inner.zip"))
        let inner = try await open("secret/inner.zip", in: stack)
        guard case .loaded(.listing(let listing)) = inner.state else {
            Issue.record("expected a listing, got \(inner.state)"); return
        }
        #expect(listing.format == .zip)
        #expect(paths(topContent(stack)).isSuperset(of: ["hello.txt", "deeper/level3.zip"]))
        #expect(inner.bytes == 1_277)

        let level3 = try await open("deeper/level3.zip", in: stack)
        #expect(level3.state == .loaded(.passwordProtected(nil)))
        #expect(level3.bytes == 0)
        #expect(!exists(level3.file))
        #expect(stack.remainingBytes == NestedPreviewLimits.maxInnerBytes - 1_277)
    }

    /// A docx is a zip by content but not an archive entry: no drill-in, nothing extracted.
    @Test func docxDoesNotOpen() async throws {
        let stack = try await makeStack(fixture("nested/docx-in-zip.zip"))
        guard case .listing(let listing) = stack.rootContent else {
            Issue.record("expected a listing, got \(stack.rootContent)"); return
        }
        let rows = flatten(listing.nodes)
        let docx = try #require(rows.first { $0.entry.path == "report.docx" })
        #expect(stack.isDrillInEnabled)
        #expect(!stack.opens(docx, from: nil))
        #expect(stack.open(docx, from: nil) == nil)
        #expect(rows.allSatisfy { !stack.opens($0, from: nil) })
        #expect(stack.levels.isEmpty)
    }

    // MARK: - Over-cap inner archives (crafted, with a small budget)

    /// A fresh folder of this test's own, removed by the caller.
    private func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("kernir-ql-s2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Writes an archive of `format` holding `files` (name, source file) in that order.
    private func craft(_ format: ArchiveFormat, _ files: [(String, URL)], to url: URL) async throws {
        let additions = files.map { ArchiveChangeSet.Addition(sourceURL: $0.1, destinationDirectory: "",
                                                               archiveName: $0.0) }
        try await ArchiveWriter.write(source: nil, changes: ArchiveChangeSet(additions: additions), format: format,
                                      to: url)
    }

    /// A 4 MiB inner "zip" (zeros, a few KB deflated) under a 1 MiB budget: the engine stops at the cap.
    @Test func innerBombOverTheBudgetIsTooLarge() async throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let zeros = dir.appendingPathComponent("zeros")
        try Data(count: 4 << 20).write(to: zeros)
        let outer = dir.appendingPathComponent("outer.zip")
        try await craft(.zip, [("bomb.zip", zeros)], to: outer)

        try await DiskGuard.run(watching: [dir]) {
            let stack = try await makeStack(outer, byteBudget: 1 << 20)
            let level = try await open("bomb.zip", in: stack)
            #expect(level.state == .loaded(.tooLarge))
            #expect(level.bytes == 0)
            #expect(exists(level.folder))
            #expect((try? FileManager.default.contentsOfDirectory(atPath: level.folder.path)) == [])
            #expect(stack.remainingBytes == 1 << 20)
            stack.back()
            #expect(!exists(level.folder))
        }
    }

    /// A single gzip stream (`bomb.zip.gz`, read raw: one entry `bomb.zip`) declares no uncompressed size, so the
    /// engine can't refuse it up front: it decodes 4 MiB (a few KB compressed) under a 1 MiB budget and must stop
    /// writing at the cap, leaving the level folder empty.
    @Test func unknownSizeBombStopsAtTheBudget() async throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let outer = dir.appendingPathComponent("bomb.zip.gz")
        try gzip(Data(repeating: 0xA5, count: 4 << 20)).write(to: outer)
        let listing = try await Archive.previewListing(at: outer, limit: 10).entries
        try #require(listing.map(\.path) == ["bomb.zip"])
        try #require(listing[0].size == nil)  // undeclared: nothing to refuse it by

        try await DiskGuard.run(watching: [dir]) {
            let stack = try await makeStack(outer, byteBudget: 1 << 20)
            let level = try await open("bomb.zip", in: stack)
            #expect(level.state == .loaded(.tooLarge))
            #expect(level.bytes == 0)
            #expect(exists(level.folder))
            #expect((try? FileManager.default.contentsOfDirectory(atPath: level.folder.path)) == [])
            #expect(stack.remainingBytes == 1 << 20)
            stack.back()
            #expect(!exists(level.folder))
        }
    }

    /// A gzip stream (RFC 1952) of `data`: Foundation's raw deflate between the header and the CRC-32/length trailer.
    private func gzip(_ data: Data) throws -> Data {
        var out = Data([0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 0xFF])
        out.append(try (data as NSData).compressed(using: .zlib) as Data)
        let table = (0..<256).map { n -> UInt32 in
            (0..<8).reduce(UInt32(n)) { c, _ in c & 1 == 1 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        }
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data { crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
        for word in [~crc, UInt32(truncatingIfNeeded: data.count)] {
            out.append(contentsOf: (0..<4).map { UInt8(truncatingIfNeeded: word >> (8 * $0)) })
        }
        return out
    }

    /// 8 MiB of zeros ahead of a small inner zip in a tar.gz: reaching it decodes them, past 4 × a 1 MiB budget
    /// (too large); a 3 MiB budget reaches it, and the chain then holds only the inner zip's bytes.
    @Test func decodingPastFourTimesTheBudgetIsTooLarge() async throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let zeros = dir.appendingPathComponent("zeros")
        try Data(count: 8 << 20).write(to: zeros)
        let innerZip = fixture("zip/one-file.zip")
        let size = try #require(NestedPreviewStack.regularFileSize(at: innerZip))
        let outer = dir.appendingPathComponent("outer.tar.gz")
        try await craft(.tarGzip, [("zeros.bin", zeros), ("inner.zip", innerZip)], to: outer)
        let order = try await Archive.previewListing(at: outer, limit: 10).entries.map(\.path)
        try #require(order == ["zeros.bin", "inner.zip"])

        try await DiskGuard.run(watching: [dir]) {
            let small = try await makeStack(outer, byteBudget: 1 << 20)
            let refused = try await open("inner.zip", in: small)
            #expect(refused.state == .loaded(.tooLarge))
            #expect(small.remainingBytes == 1 << 20)

            let large = try await makeStack(outer, byteBudget: 3 << 20)
            let opened = try await open("inner.zip", in: large)
            guard case .loaded(.listing) = opened.state else {
                Issue.record("expected a listing, got \(opened.state)"); return
            }
            #expect(opened.bytes == size)
            #expect(large.remainingBytes == (3 << 20) - size)
        }
    }

    // MARK: - Where and how the engine runs

    /// The engine extracts synchronously on its caller's thread: the extractor never calls it on the main actor,
    /// even from a main-actor caller.
    /// Under Swift 6.0 mode a nonisolated async func runs off the main actor anyway: this does not pin `@concurrent`.
    @Test func engineRunsOffTheMainThread() async throws {
        let onMain = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        let extractor = PreviewEntryExtractor { _, _, _, _ in
            onMain.withLock { $0 = pthread_main_np() != 0 }
        }
        try await extractor.extract(archive: URL(fileURLWithPath: "/nonexistent.zip"), path: "a.zip",
                                    to: URL(fileURLWithPath: "/nonexistent/a.zip"), maxBytes: 1)
        #expect(onMain.withLock { $0 } == false)
    }

    /// A DiskGuard trip (here a 200 ms timeout on an engine that runs until cancelled) reaches the engine through
    /// `open`, so the body ends with no abort: the stack is closed, the level folder (with what the engine wrote) is
    /// gone and the trip reason is reported.
    @Test func diskGuardTripCancelsTheExtraction() async throws {
        let destination = OSAllocatedUnfairLock<URL?>(initialState: nil)
        let sawCancellation = OSAllocatedUnfairLock(initialState: false)
        let extractor = PreviewEntryExtractor { _, _, file, _ in
            destination.withLock { $0 = file }
            try Data(count: 1024).write(to: file.deletingLastPathComponent().appendingPathComponent(".partial"))
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
            sawCancellation.withLock { $0 = true }
            throw ArchiveError.cancelled
        }
        let url = fixture("nested/zip-in-zip.zip")
        let stack = NestedPreviewStack(rootURL: url, rootContent: try await PreviewLoader.load(url),
                                       extractor: extractor)
        let (result, tripped) = try await DiskGuard.guarded(watching: [], timeout: .milliseconds(200)) {
            _ = try await open("archives/inner.zip", in: stack)
        }
        #expect(tripped?.hasPrefix("timeout") == true)
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(sawCancellation.withLock { $0 })
        #expect(stack.levels.isEmpty)
        #expect(!stack.isBusy)
        let folder = try #require(destination.withLock { $0 }).deletingLastPathComponent()
        #expect(!exists(folder))
    }

    /// The engine runs in the stack's task, so Back cancels it (a detached task would not see the cancellation).
    @Test func backCancelsTheEngine() async throws {
        let (started, startedContinuation) = AsyncStream.makeStream(of: Void.self)
        let sawCancellation = OSAllocatedUnfairLock(initialState: false)
        let extractor = PreviewEntryExtractor { _, _, _, _ in
            startedContinuation.yield()
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
            sawCancellation.withLock { $0 = true }
            throw ArchiveError.cancelled
        }
        let url = fixture("nested/zip-in-zip.zip")
        let stack = NestedPreviewStack(rootURL: url, rootContent: try await PreviewLoader.load(url),
                                       extractor: extractor)
        guard case .listing(let listing) = stack.rootContent else { Issue.record("expected a listing"); return }
        let row = try #require(flatten(listing.nodes).first { $0.entry.path == "archives/inner.zip" })
        let task = try #require(stack.open(row, from: nil))
        let folder = try #require(stack.levels.first?.folder)
        var iterator = started.makeAsyncIterator()
        _ = await iterator.next()
        stack.back()
        await task.value
        #expect(sawCancellation.withLock { $0 })
        #expect(!stack.isBusy)
        #expect(!exists(folder))
    }

    /// The real engine honours cancellation through the extractor and leaves nothing at the destination.
    @Test func cancelledExtractionThrowsCancelledAndLeavesNothing() async throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let destination = dir.appendingPathComponent("inner.zip")
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await PreviewEntryExtractor().extract(archive: fixture("nested/zip-in-zip.zip"),
                                                      path: "archives/inner.zip", to: destination, maxBytes: 1 << 20)
        }
        await #expect(throws: ArchiveError.cancelled) { try await task.value }
        #expect((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) == [])
    }
}
