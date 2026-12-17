import AppIntents
import Foundation
import Testing
import KernirCore
@testable import Kernir

/// Shortcuts' List Archive Contents intent: an `IntentFile` in, Archive Item values out. Not in the
/// shared harness (AppIntents needs the app target).
struct ListArchiveContentsIntentTests {
    private static func workspace() -> ShortcutWorkspace {
        var workspace = ShortcutWorkspace()
        workspace.root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ListIntent-\(UUID().uuidString)", isDirectory: true)
        workspace.rememberedPassword = { _ in nil }
        workspace.heldRuns = ShortcutHeldRuns()
        return workspace
    }

    /// The entities are the core's items, in order: ids are "<index>:<path>", paths the entry paths,
    /// the other properties carried over, and the text form is the path.
    @Test(.enabled(if: Fixture.isReadable))
    func listsByFileURL() async throws {
        let archive = try Fixture.copy("zip/macos-finder.zip")
        let workspace = Self.workspace()
        defer {
            try? FileManager.default.removeItem(at: archive.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: workspace.root)
        }
        let entities = try await ListArchiveContentsIntent.run(archive: IntentFile(fileURL: archive), password: nil,
                                                               workspace: workspace)
        let items = try await ShortcutArchiveActions.list(archive: archive, password: nil, workspace: workspace)
        #expect(!items.isEmpty)
        #expect(entities.map(\.id) == items.enumerated().map { index, item in "\(index):\(item.path)" })
        #expect(entities.map(\.path) == items.map(\.path))
        #expect(entities.map(\.name) == items.map(\.name))
        #expect(entities.map(\.isFolder) == items.map(\.isFolder))
        #expect(entities.map(\.size) == items.map { item in item.size.map { Int($0) } })
        #expect(entities.map(\.modified) == items.map(\.modified))
        #expect(entities.map(\.isEncrypted) == items.map(\.isEncrypted))
        #expect(!entities.contains { $0.path.hasPrefix("__MACOSX") })
        for entity in entities {
            #expect(String(localized: entity.displayRepresentation.title) == entity.path)
        }
    }

    /// A file that comes as data (no URL) lists the same; its copy in `in` is removed after.
    @Test(.enabled(if: Fixture.isReadable))
    func listsFromData() async throws {
        let archive = try Fixture.copy("7z/unicode.7z")
        let workspace = Self.workspace()
        defer {
            try? FileManager.default.removeItem(at: archive.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: workspace.root)
        }
        let input = IntentFile(data: try Data(contentsOf: archive), filename: "unicode.7z")
        let entities = try await ListArchiveContentsIntent.run(archive: input, password: nil, workspace: workspace)
        let entries = try await Archive.open(at: archive, password: nil).entries
        #expect(entities.map(\.id) == entries.enumerated().map { index, entry in "\(index):\(entry.path)" })
        let inbox = workspace.root.appendingPathComponent("in", isDirectory: true)
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: inbox.path)) ?? []).isEmpty)
    }

    /// Items are never stored: the query resolves no id.
    @Test func queryResolvesNoIDs() async throws {
        let found = try await ArchiveItemQuery().entities(for: ["0:hello.txt"])
        #expect(found.isEmpty)
    }

    /// Two entries with one path (an archive may hold both) keep ids of their own.
    @Test func duplicatePathsKeepTheirOwnIDs() async throws {
        var workspace = Self.workspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let entry = ArchiveEntry(path: "a.txt", isDirectory: false, size: 1, compressedSize: nil, modificationDate: nil)
        workspace.open = { url, _ in FakeReader(entries: [entry, entry], url: url) }
        let entities = try await ListArchiveContentsIntent.run(archive: IntentFile(data: Data("x".utf8), filename: "x.zip"),
                                                               password: nil, workspace: workspace)
        #expect(entities.map(\.id) == ["0:a.txt", "1:a.txt"])
        #expect(entities.map(\.path) == ["a.txt", "a.txt"])
    }

    /// The engine's cancel ends the action as a `CancellationError` (Shortcuts stops without an error).
    @Test func engineCancelIsACancellationError() async throws {
        var workspace = Self.workspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        workspace.open = { _, _ in throw ArchiveError.cancelled }
        await #expect(throws: CancellationError.self) {
            try await ListArchiveContentsIntent.run(archive: IntentFile(data: Data("x".utf8), filename: "x.zip"),
                                                    password: nil, workspace: workspace)
        }
    }

    @Test(.enabled(if: Fixture.isReadable))
    func runWithoutPasswordNeedsOne() async throws {
        let archive = try Fixture.copy("7z/encrypted-headers.7z")
        let workspace = Self.workspace()
        defer {
            try? FileManager.default.removeItem(at: archive.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: workspace.root)
        }
        await #expect(throws: ShortcutActionError.passwordNeeded) {
            try await ListArchiveContentsIntent.run(archive: IntentFile(fileURL: archive), password: nil,
                                                    workspace: workspace)
        }
    }

    /// perform() on a header-encrypted 7z with no password asks for one: AppIntents' needs-value
    /// error, neither the archive's error nor the action's own; `run` itself throws the action's own
    /// `passwordNeeded` (what perform maps).
    @Test(.enabled(if: Fixture.isReadable))
    func performWithoutPasswordThrows() async throws {
        let archive = try Fixture.copy("7z/encrypted-headers.7z")
        let workspace = Self.workspace()
        defer {
            try? FileManager.default.removeItem(at: archive.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: workspace.root)
        }
        await #expect(throws: ShortcutActionError.passwordNeeded) {
            try await ListArchiveContentsIntent.run(archive: IntentFile(fileURL: archive), password: nil,
                                                    workspace: workspace)
        }
        var intent = ListArchiveContentsIntent()
        intent.archive = IntentFile(fileURL: archive)
        intent.password = nil
        do {
            _ = try await intent.perform()
            Issue.record("perform succeeded without a password")
        } catch {
            #expect(!(error is ArchiveError) && !(error is ShortcutActionError), "\(type(of: error))")
        }
    }
}
