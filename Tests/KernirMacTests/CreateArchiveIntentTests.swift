import AppIntents
import CryptoKit
import Foundation
import Testing
import KernirCore
@testable import Kernir

/// Shortcuts' Create Archive intent: `IntentFile`s in, the new archive out as a file. Not in the
/// shared harness (AppIntents needs the app target).
struct CreateArchiveIntentTests {
    private static func workspace() -> ShortcutWorkspace {
        var workspace = ShortcutWorkspace()
        workspace.root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CreateIntent-\(UUID().uuidString)", isDirectory: true)
        workspace.rememberedPassword = { _ in nil }
        workspace.heldRuns = ShortcutHeldRuns()
        return workspace
    }

    private static func children(of folder: URL) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Each file's path in `archive` → the SHA-256 of its bytes.
    private static func digests(of archive: URL) async throws -> [String: String] {
        let reader = try await Archive.open(at: archive)
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("CreateIntentOut-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: out) }
        try await reader.extract(nil, to: out, progress: nil)
        var result: [String: String] = [:]
        for entry in reader.entries where !entry.isDirectory {
            result[entry.path] = sha256(try Data(contentsOf: out.appendingPathComponent(entry.path)))
        }
        return result
    }

    /// The Format choices are exactly the writable formats, ZIP first (the default).
    @Test func formatChoicesAreTheWritableFormats() {
        #expect(ShortcutArchiveFormat.allCases.map(\.format) == ArchiveFormat.writable)
        #expect(ShortcutArchiveFormat.allCases.first == .zip)
    }

    /// Files by URL (a file and a folder) make an archive with their paths and bytes, named after
    /// the typed name; Progress reaches the handler.
    @Test(arguments: [ShortcutArchiveFormat.zip, .sevenZip])
    func createsByFileURL(_ format: ShortcutArchiveFormat) async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("CreateIntentIn-\(UUID().uuidString)", isDirectory: true)
        let workspace = Self.workspace()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: workspace.root)
        }
        let docs = folder.appendingPathComponent("docs", isDirectory: true)
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("a.txt")
        try Data("alpha".utf8).write(to: file)
        try Data("inner".utf8).write(to: docs.appendingPathComponent("readme.txt"))
        let progress = Progress()
        let result = try await CreateArchiveIntent.run(files: [IntentFile(fileURL: file), IntentFile(fileURL: docs)],
                                                       format: format, name: "Bundle", password: nil,
                                                       progress: ShortcutProgress(progress).handler,
                                                       workspace: workspace)
        #expect(result.filename == "Bundle." + format.format.fileExtension)
        let archive = try #require(result.fileURL)
        #expect(try await Self.digests(of: archive)
                == ["a.txt": Self.sha256(Data("alpha".utf8)), "docs/readme.txt": Self.sha256(Data("inner".utf8))])
        #expect(progress.totalUnitCount == 1000)
        #expect(progress.completedUnitCount == 1000)
    }

    /// Files that come as data (no URL) go in under their filenames; their `in` copies are removed
    /// afterwards. One data file names the archive.
    @Test func createsFromData() async throws {
        let workspace = Self.workspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let one = try await CreateArchiveIntent.run(files: [IntentFile(data: Data("hello".utf8), filename: "hello.txt")],
                                                    format: .zip, name: nil, password: nil, workspace: workspace)
        #expect(one.filename == "hello.txt.zip")
        let two = try await CreateArchiveIntent.run(
            files: [IntentFile(data: Data("hello".utf8), filename: "hello.txt"),
                    IntentFile(data: Data("other".utf8), filename: "other.txt")],
            format: .tarGzip, name: nil, password: nil, workspace: workspace)
        #expect(two.filename == CompressPlan.defaultBase + ".tar.gz")
        #expect(try await Self.digests(of: try #require(two.fileURL))
                == ["hello.txt": Self.sha256(Data("hello".utf8)), "other.txt": Self.sha256(Data("other".utf8))])
        #expect(Self.children(of: workspace.root.appendingPathComponent("in", isDirectory: true)).isEmpty)
    }

    /// A later file that can't come in (no URL it can read, no data) fails the action with an
    /// `ArchiveError.io`, and the earlier file's copy under `in` is removed.
    @Test func aLaterFileThatFailsLeavesNothing() async throws {
        let workspace = Self.workspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("CreateIntentMissing-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("gone.txt")
        do {
            _ = try await CreateArchiveIntent.run(
                files: [IntentFile(data: Data("hello".utf8), filename: "hello.txt"), IntentFile(fileURL: missing)],
                format: .zip, name: nil, password: nil, workspace: workspace)
            Issue.record("run succeeded with a file that can't be read")
        } catch let error as ArchiveError {
            guard case .io = error else {
                Issue.record("expected ArchiveError.io, got \(error)")
                return
            }
        }
        #expect(Self.children(of: workspace.root.appendingPathComponent("in", isDirectory: true)).isEmpty)
        #expect(Self.children(of: workspace.root).allSatisfy { $0 == "in" })
    }

    /// The engine's cancel ends the action as a `CancellationError` (Shortcuts stops without an
    /// error); the data copies and the run are gone.
    @Test func engineCancelIsACancellationError() async throws {
        let workspace = Self.workspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let files = (0..<50).map { index in
            IntentFile(data: Data(String(repeating: "\(index)", count: 4096).utf8), filename: "f\(index).txt")
        }
        let task = Task {
            try await CreateArchiveIntent.run(files: files, format: .zip, name: nil, password: nil,
                                              progress: { _, _ in withUnsafeCurrentTask { $0?.cancel() } },
                                              workspace: workspace)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(Self.children(of: workspace.root.appendingPathComponent("in", isDirectory: true)).isEmpty)
        #expect(Self.children(of: workspace.root).allSatisfy { $0 == "in" })
    }

    /// No files: the action's own error, not a crash or an empty archive.
    @Test func noFilesThrows() async throws {
        let workspace = Self.workspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        await #expect(throws: ShortcutActionError.nothingToArchive) {
            try await CreateArchiveIntent.run(files: [], format: .zip, name: nil, password: nil, workspace: workspace)
        }
    }
}
