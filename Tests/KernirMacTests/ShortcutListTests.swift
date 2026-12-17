import Foundation
import Testing
import KernirCore
@testable import Kernir

/// Shortcuts' List Archive Contents core (`ShortcutArchiveActions.list`): the engine's entries in
/// their order, Finder metadata left out, Extract's password rules, and nothing written. Every test
/// works in a temporary root of its own.
struct ShortcutListTests {
    typealias Manifest = ShortcutArchiveActionsTests.Manifest

    private static var manifest: Manifest { ShortcutArchiveActionsTests.manifest }

    /// A workspace in a fresh root (never created by `list`); no remembered passwords.
    private static func workspace() -> ShortcutWorkspace {
        var workspace = ShortcutWorkspace()
        workspace.root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShortcutList-\(UUID().uuidString)", isDirectory: true)
        workspace.rememberedPassword = { _ in nil }
        return workspace
    }

    /// Runs `body` with a copy of the fixture and a fresh workspace, then removes both.
    private static func withFixture<T>(_ file: String, _ body: (URL, ShortcutWorkspace) async throws -> T)
        async throws -> T {
        let archive = try Fixture.copy(file)
        let workspace = workspace()
        defer {
            try? FileManager.default.removeItem(at: archive.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: workspace.root)
        }
        return try await body(archive, workspace)
    }

    private static func item(_ file: String) -> Manifest.Item? {
        manifest.fixtures.first { $0.file == file }
    }

    /// The item fields match the entry they come from.
    private static func expectSameFields(_ items: [ShortcutArchiveItem], _ entries: [ArchiveEntry],
                                         sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(items.map(\.path) == entries.map(\.path), sourceLocation: sourceLocation)
        #expect(items.map(\.name) == entries.map(\.name), sourceLocation: sourceLocation)
        #expect(items.map(\.isFolder) == entries.map(\.isDirectory), sourceLocation: sourceLocation)
        #expect(items.map(\.size) == entries.map(\.size), sourceLocation: sourceLocation)
        #expect(items.map(\.modified) == entries.map(\.modificationDate), sourceLocation: sourceLocation)
        #expect(items.map(\.isEncrypted) == entries.map(\.isEncrypted), sourceLocation: sourceLocation)
    }

    // MARK: Entries

    /// The spec's acceptance: the same paths as `Archive.open(...).entries` minus macOS metadata,
    /// in the same order, with the entries' fields; the manifest's non-metadata entries, each once;
    /// nothing written.
    @Test(.enabled(if: Fixture.isReadable), arguments: ["zip/macos-finder.zip", "7z/unicode.7z"])
    func listsTheEntriesWithoutMetadata(_ file: String) async throws {
        let fixture = try #require(Self.item(file))
        try await Self.withFixture(file) { archive, workspace in
            let items = try await ShortcutArchiveActions.list(archive: archive, password: nil, workspace: workspace)
            let all = try await Archive.open(at: archive, password: nil).entries
            let entries = all.filter { !$0.isMacOSMetadata }
            Self.expectSameFields(items, entries)
            let expected = (fixture.entries ?? []).filter { !ShortcutArchiveActions.isHidden($0.path) }
            #expect(Set(items.map(\.path)) == Set(expected.map(\.path)))
            #expect(items.count == expected.count, "each entry once")
            if file == "zip/macos-finder.zip" {
                #expect(all.count > entries.count, "the fixture has metadata to leave out")
            }
            #expect(!FileManager.default.fileExists(atPath: workspace.root.path), "list writes nothing")
        }
    }

    /// Is Folder, Size and Encrypted as the manifest has them (size for files, encrypted where listed).
    @Test(.enabled(if: Fixture.isReadable), arguments: ["zip/macos-finder.zip", "7z/unicode.7z", "zip/aes256.zip"])
    func fieldsMatchTheManifest(_ file: String) async throws {
        let fixture = try #require(Self.item(file))
        try await Self.withFixture(file) { archive, workspace in
            let items = try await ShortcutArchiveActions.list(archive: archive, password: nil, workspace: workspace)
            for entry in fixture.entries ?? [] where !ShortcutArchiveActions.isHidden(entry.path) {
                let item = try #require(items.first(where: { $0.path == entry.path }), "\(file): \(entry.path)")
                #expect(item.isFolder == entry.dir, "\(file): \(entry.path)")
                #expect(item.name == (entry.path as NSString).lastPathComponent, "\(file): \(entry.path)")
                if !entry.dir { #expect(item.size == entry.size, "\(file): \(entry.path)") }
                if let encrypted = entry.encrypted { #expect(item.isEncrypted == encrypted, "\(file): \(entry.path)") }
            }
        }
    }

    /// Metadata as the app and Extract hide it (also what is inside a `._` folder) is left out;
    /// everything else keeps the engine's order, parents included as the engine gives them.
    @Test func leavesOutHiddenMetadataInOrder() async throws {
        func entry(_ path: String, _ isDirectory: Bool = false) -> ArchiveEntry {
            ArchiveEntry(path: path, isDirectory: isDirectory, size: isDirectory ? nil : 1, compressedSize: nil,
                         modificationDate: nil)
        }
        let entries = [entry("b.txt"), entry("__MACOSX", true), entry("__MACOSX/._b.txt"), entry("a", true),
                       entry("a/._x"), entry("._d", true), entry("._d/inner"), entry("a/c.txt"), entry(".DS_Store")]
        var workspace = Self.workspace()
        workspace.open = { url, _ in FakeReader(entries: entries, url: url) }
        let items = try await ShortcutArchiveActions.list(archive: URL(fileURLWithPath: "/nonexistent/x.zip"),
                                                          password: nil, workspace: workspace)
        #expect(items.map(\.path) == ["b.txt", "a", "a/c.txt", ".DS_Store"])
        #expect(items.map(\.name) == ["b.txt", "a", "c.txt", ".DS_Store"])
        #expect(!FileManager.default.fileExists(atPath: workspace.root.path))
    }

    // MARK: Passwords

    /// A zip with encrypted files lists without a password (its names aren't encrypted).
    @Test(.enabled(if: Fixture.isReadable))
    func encryptedZipListsWithoutAPassword() async throws {
        try await Self.withFixture("zip/aes256.zip") { archive, workspace in
            for typed in [nil, ""] as [String?] {
                let items = try await ShortcutArchiveActions.list(archive: archive, password: typed,
                                                                  workspace: workspace)
                let entries = try await Archive.open(at: archive, password: nil).entries
                Self.expectSameFields(items, entries)
                #expect(items.contains { $0.isEncrypted })
            }
        }
    }

    /// An encrypted zip lists with no password, but a wrong one fails to open (per Fixtures/manifest.json):
    /// a wrong remembered one (none typed) asks at run time, a wrong typed
    /// one is the archive's own error, as in Extract.
    @Test(.enabled(if: Fixture.isReadable))
    func encryptedZipWithAWrongPassword() async throws {
        try await Self.withFixture("zip/aes256.zip") { archive, workspace in
            let wrong = Self.manifest.wrongPassword
            var remembering = workspace
            remembering.rememberedPassword = { _ in wrong }
            for typed in [nil, ""] as [String?] {
                await #expect(throws: ShortcutActionError.passwordNeeded) {
                    try await ShortcutArchiveActions.list(archive: archive, password: typed, workspace: remembering)
                }
            }
            await #expect(throws: ArchiveError.wrongPassword) {
                try await ShortcutArchiveActions.list(archive: archive, password: wrong, workspace: workspace)
            }
            await #expect(throws: ArchiveError.wrongPassword) {
                try await ShortcutArchiveActions.list(archive: archive, password: wrong, workspace: remembering)
            }
        }
    }

    /// A 7z with encrypted headers can't be listed without a password: the intent asks. With the
    /// password it lists the manifest's entries, as the engine gives them.
    @Test(.enabled(if: Fixture.isReadable))
    func headerEncrypted7zNeedsAPassword() async throws {
        let fixture = try #require(Self.item("7z/encrypted-headers.7z"))
        try await Self.withFixture("7z/encrypted-headers.7z") { archive, workspace in
            for typed in [nil, ""] as [String?] {
                await #expect(throws: ShortcutActionError.passwordNeeded) {
                    try await ShortcutArchiveActions.list(archive: archive, password: typed, workspace: workspace)
                }
            }
            let password = Self.manifest.password
            let items = try await ShortcutArchiveActions.list(archive: archive, password: password,
                                                              workspace: workspace)
            let entries = try await Archive.open(at: archive, password: password).entries
            Self.expectSameFields(items, entries)
            #expect(Set(items.map(\.path)) == Set((fixture.entries ?? []).map(\.path)))
        }
    }

    /// A typed wrong password is the archive's own error, as in Extract.
    @Test(.enabled(if: Fixture.isReadable))
    func wrongPasswordPassesThrough() async throws {
        try await Self.withFixture("7z/encrypted-headers.7z") { archive, workspace in
            await #expect(throws: ArchiveError.wrongPassword) {
                try await ShortcutArchiveActions.list(archive: archive, password: Self.manifest.wrongPassword,
                                                      workspace: workspace)
            }
        }
    }

    /// A wrong remembered password (none typed) asks for one instead of failing; a right one lists.
    @Test(.enabled(if: Fixture.isReadable))
    func rememberedPasswordForTheSamePath() async throws {
        try await Self.withFixture("7z/encrypted-headers.7z") { archive, workspace in
            var workspace = workspace
            let wrong = Self.manifest.wrongPassword
            workspace.rememberedPassword = { _ in wrong }
            for typed in [nil, ""] as [String?] {
                await #expect(throws: ShortcutActionError.passwordNeeded) {
                    try await ShortcutArchiveActions.list(archive: archive, password: typed, workspace: workspace)
                }
            }
            let expected = archive.standardizedFileURL.path
            let password = Self.manifest.password
            workspace.rememberedPassword = { $0.path == expected ? password : nil }
            let roundabout = archive.deletingLastPathComponent().appendingPathComponent(".")
                .appendingPathComponent(archive.lastPathComponent)
            let items = try await ShortcutArchiveActions.list(archive: roundabout, password: nil, workspace: workspace)
            #expect(!items.isEmpty)
        }
    }

    /// No error text names the password: none, a wrong typed one, a wrong remembered one.
    @Test(.enabled(if: Fixture.isReadable))
    func errorsNeverShowThePassword() async throws {
        try await Self.withFixture("7z/encrypted-headers.7z") { archive, workspace in
            let wrong = Self.manifest.wrongPassword
            for (typed, remembered) in [(nil, nil), (wrong, nil), (nil, wrong)] as [(String?, String?)] {
                var workspace = workspace
                workspace.rememberedPassword = { _ in remembered }
                do {
                    _ = try await ShortcutArchiveActions.list(archive: archive, password: typed, workspace: workspace)
                    Issue.record("list succeeded without the right password")
                } catch {
                    let texts = [(error as? LocalizedError)?.errorDescription ?? "", error.localizedDescription]
                    #expect(texts[0] != "", "\(type(of: error)) has a description")
                    for text in texts {
                        #expect(!text.contains(Self.manifest.password) && !text.contains(wrong))
                    }
                }
            }
        }
    }
}
