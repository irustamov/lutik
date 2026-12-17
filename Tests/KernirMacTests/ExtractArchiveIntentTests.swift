import AppIntents
import CryptoKit
import Foundation
import Testing
import KernirCore
@testable import Kernir

/// Shortcuts' Extract Archive intent: an `IntentFile` in, the extracted items out as files. Not in the
/// shared harness (AppIntents needs the app target).
struct ExtractArchiveIntentTests {
    private static func sha256(_ url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
    }

    private static func workspace() -> ShortcutWorkspace {
        var workspace = ShortcutWorkspace()
        workspace.root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ExtractIntent-\(UUID().uuidString)", isDirectory: true)
        workspace.rememberedPassword = { _ in nil }
        workspace.heldRuns = ShortcutHeldRuns()
        return workspace
    }

    private static func children(of folder: URL) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
    }

    /// Nothing returned gets the "No files to return" dialog (Siri and Spotlight would end silently otherwise).
    @Test func emptyResultGetsTheNoFilesDialog() {
        #expect(ExtractArchiveIntent.resultDialog(itemCount: 0) == .empty)
        #expect(ExtractArchiveIntent.resultDialog(itemCount: 3) == .extracted(3))
    }

    /// The intent's work on a fixture by file URL: hello.txt's name and bytes come back.
    @Test(.enabled(if: Fixture.isReadable), arguments: ["zip/deflate.zip", "7z/lzma2.7z"])
    func extractsByFileURL(_ file: String) async throws {
        let archive = try Fixture.copy(file)
        let workspace = Self.workspace()
        defer {
            try? FileManager.default.removeItem(at: archive.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: workspace.root)
        }
        let files = try await ExtractArchiveIntent.run(archive: IntentFile(fileURL: archive), password: nil,
                                                       onlyItems: nil, workspace: workspace)
        #expect(files.map(\.filename).sorted() == ["docs", "empty-dir", "empty.txt", "hello.txt"])
        let hello = try #require(files.first { $0.filename == "hello.txt" }?.fileURL)
        #expect(try Self.sha256(hello) == "41aa1e7b202cb5effdebd56bfaf2b8d18d27065eb5ccca5db854cd828312018e")
    }

    /// A file that comes as data (no URL) is written to the workspace's `in` folder and removed after.
    @Test(.enabled(if: Fixture.isReadable))
    func extractsFromData() async throws {
        let archive = try Fixture.copy("zip/one-file.zip")
        let workspace = Self.workspace()
        defer {
            try? FileManager.default.removeItem(at: archive.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: workspace.root)
        }
        let input = IntentFile(data: try Data(contentsOf: archive), filename: "one-file.zip")
        let files = try await ExtractArchiveIntent.run(archive: input, password: nil, onlyItems: nil,
                                                       workspace: workspace)
        #expect(files.count == 1)
        let inbox = workspace.root.appendingPathComponent("in", isDirectory: true)
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: inbox.path)) ?? []).isEmpty)
    }

    /// A file URL that can't be read and comes with no data fails with an I/O error naming the file,
    /// instead of passing an empty file on; nothing is left in `in`.
    @Test func unreadableURLWithoutDataThrows() async throws {
        let workspace = Self.workspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let missing = workspace.root.appendingPathComponent("gone", isDirectory: true)
            .appendingPathComponent("lost.zip")
        do {
            _ = try await ShortcutsIntentFile.withLocalURL(of: IntentFile(fileURL: missing), in: workspace.root) { _ in
                Issue.record("body ran without the file's contents")
            }
            Issue.record("withLocalURL passed an empty file on")
        } catch let error as ArchiveError {
            guard case .io(let detail) = error else { Issue.record("\(error)"); return }
            #expect(detail.contains("lost.zip"))
        }
        let inbox = workspace.root.appendingPathComponent("in", isDirectory: true)
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: inbox.path)) ?? []).isEmpty)
    }

    /// A readable file URL is used in place even when the file is empty: no copy under `in`.
    @Test func readableEmptyURLIsUsedInPlace() async throws {
        let workspace = Self.workspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        try FileManager.default.createDirectory(at: workspace.root, withIntermediateDirectories: true)
        let empty = workspace.root.appendingPathComponent("empty.zip")
        try Data().write(to: empty)
        let used = try await ShortcutsIntentFile.withLocalURL(of: IntentFile(fileURL: empty), in: workspace.root) { $0 }
        #expect(used.standardizedFileURL == empty.standardizedFileURL)
        #expect(Self.children(of: workspace.root.appendingPathComponent("in", isDirectory: true)).isEmpty)
    }

    /// A sweep while the action runs leaves its in/<uuid> copy (locked) whatever its age, and still
    /// sweeps a stale unlocked one next to it.
    @Test func liveInputSurvivesTheSweep() async throws {
        let workspace = Self.workspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let inbox = workspace.root.appendingPathComponent("in", isDirectory: true)
        let stale = inbox.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: true)
        let old = Date().addingTimeInterval(-2 * 60 * 60)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: stale.path)
        let input = IntentFile(data: Data("live".utf8), filename: "live.zip")
        let survived = try await ShortcutsIntentFile.withLocalURL(of: input, in: workspace.root) { url -> Bool in
            try FileManager.default.setAttributes([.modificationDate: old],
                                                  ofItemAtPath: url.deletingLastPathComponent().path)
            ShortcutArchiveActions.sweep(workspace: workspace)
            return FileManager.default.fileExists(atPath: url.path)
        }
        #expect(survived)
        #expect(!FileManager.default.fileExists(atPath: stale.path), "a stale unlocked input is swept")
        #expect(Self.children(of: inbox).isEmpty)
    }

    /// The in/<uuid> copy goes when the body throws and when it is cancelled.
    @Test func inputCopyGoesOnThrowAndCancel() async throws {
        struct Failure: Error {}
        let root = Self.workspace().root
        defer { try? FileManager.default.removeItem(at: root) }
        let inbox = root.appendingPathComponent("in", isDirectory: true)
        let data = Data("input".utf8)
        await #expect(throws: Failure.self) {
            try await ShortcutsIntentFile.withLocalURL(of: IntentFile(data: data, filename: "x.zip"),
                                                       in: root) { url -> Bool in
                #expect(FileManager.default.fileExists(atPath: url.path))
                throw Failure()
            }
        }
        #expect(Self.children(of: inbox).isEmpty)
        let task = Task {
            try await ShortcutsIntentFile.withLocalURL(of: IntentFile(data: data, filename: "x.zip"),
                                                       in: root) { _ -> Bool in
                withUnsafeCurrentTask { $0?.cancel() }
                try Task.checkCancellation()
                return true
            }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(Self.children(of: inbox).isEmpty)
    }

    /// The engine's cancel ends the action as a `CancellationError` (Shortcuts stops without an error).
    @Test func engineCancelIsACancellationError() async throws {
        var workspace = Self.workspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        workspace.open = { _, _ in throw ArchiveError.cancelled }
        await #expect(throws: CancellationError.self) {
            try await ExtractArchiveIntent.run(archive: IntentFile(data: Data("x".utf8), filename: "x.zip"),
                                               password: nil, onlyItems: nil, workspace: workspace)
        }
        #expect(Self.children(of: workspace.root.appendingPathComponent("in", isDirectory: true)).isEmpty)
    }

    /// The engine's progress reaches the handler the intent passes (`ShortcutProgress`).
    @Test func runReportsTheEngineProgress() async throws {
        var workspace = Self.workspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let entries = ["a.txt", "b.txt"].map { path in
            ArchiveEntry(path: path, isDirectory: false, size: 1, compressedSize: nil, modificationDate: nil)
        }
        workspace.open = { url, _ in FakeReader(entries: entries, url: url) }
        let progress = Progress()
        let files = try await ExtractArchiveIntent.run(archive: IntentFile(data: Data("x".utf8), filename: "x.zip"),
                                                       password: nil, onlyItems: nil,
                                                       progress: ShortcutProgress(progress).handler,
                                                       workspace: workspace)
        #expect(files.map(\.filename) == ["a.txt", "b.txt"])
        #expect(progress.totalUnitCount == 1000)
        #expect(progress.completedUnitCount == 1000)
    }

    /// perform() on a password archive with no password asks for one: it throws AppIntents'
    /// needs-value error, neither the archive's error nor the action's own; `run` itself throws the
    /// action's own `passwordNeeded` (what perform maps).
    @Test(.enabled(if: Fixture.isReadable))
    func performWithoutPasswordThrows() async throws {
        let archive = try Fixture.copy("zip/aes256.zip")
        let workspace = Self.workspace()
        defer {
            try? FileManager.default.removeItem(at: archive.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: workspace.root)
        }
        await #expect(throws: ShortcutActionError.passwordNeeded) {
            try await ExtractArchiveIntent.run(archive: IntentFile(fileURL: archive), password: nil, onlyItems: nil,
                                               workspace: workspace)
        }
        var intent = ExtractArchiveIntent()
        intent.archive = IntentFile(fileURL: archive)
        intent.password = nil
        intent.onlyItems = nil
        do {
            _ = try await intent.perform()
            Issue.record("perform succeeded without a password")
        } catch {
            #expect(!(error is ArchiveError) && !(error is ShortcutActionError), "\(type(of: error))")
        }
    }

    /// The action sweeps stale output before it runs.
    @Test(.enabled(if: Fixture.isReadable))
    func runSweepsStaleOutputFirst() async throws {
        let archive = try Fixture.copy("zip/one-file.zip")
        let workspace = Self.workspace()
        defer {
            try? FileManager.default.removeItem(at: archive.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: workspace.root)
        }
        let stale = workspace.root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-2 * 60 * 60)],
                                              ofItemAtPath: stale.path)
        let files = try await ExtractArchiveIntent.run(archive: IntentFile(fileURL: archive), password: nil,
                                                       onlyItems: nil, workspace: workspace)
        #expect(files.count == 1)
        #expect(!FileManager.default.fileExists(atPath: stale.path))
    }

    @Test(.enabled(if: Fixture.isReadable))
    func runWithoutPasswordNeedsOne() async throws {
        let archive = try Fixture.copy("zip/aes256.zip")
        let workspace = Self.workspace()
        defer {
            try? FileManager.default.removeItem(at: archive.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: workspace.root)
        }
        await #expect(throws: ShortcutActionError.passwordNeeded) {
            try await ExtractArchiveIntent.run(archive: IntentFile(fileURL: archive), password: nil, onlyItems: nil,
                                               workspace: workspace)
        }
    }
}
