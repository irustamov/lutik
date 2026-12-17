import CryptoKit
import Foundation
import Testing
import KernirCore
@testable import Kernir

/// Shortcuts' Extract Archive core (`ShortcutArchiveActions.extract`): fixture bytes, passwords,
/// no partial output, Only These Items, lone split parts, the sweep (1 h; 24 h for a run still
/// staging). Every test works in a temporary root of its own.
struct ShortcutArchiveActionsTests {
    struct Manifest: Decodable, Sendable {
        struct Entry: Decodable, Sendable {
            let path: String
            let dir: Bool
            let sha256: String?
            let symlink: String?
            let size: Int64?
            let encrypted: Bool?
        }
        struct Item: Decodable, Sendable {
            let file: String
            let open: String
            let extract: String
            let password: String?
            let tags: [String]?
            let entries: [Entry]?
        }
        let password: String
        let wrongPassword: String
        let fixtures: [Item]
    }

    static let manifest: Manifest = {
        let url = Fixture.root.appendingPathComponent("manifest.json")
        return (try? JSONDecoder().decode(Manifest.self, from: Data(contentsOf: url)))
            ?? Manifest(password: "", wrongPassword: "", fixtures: [])
    }()

    /// Every fixture that opens and extracts without a password, in all formats. Left out:
    /// - case-twins: README and Readme collide on a case-insensitive volume (CaseTwinExtractTests covers them);
    /// - legacy-encoding: their names are the engine's code-page guess, checked in KernirCore's FixtureTests,
    ///   not something this action adds to;
    /// - libarchive-bug: known engine gaps, reported as known issues by KernirCore's FixtureTests.
    /// Symlink entries are skipped per entry in `extractsFixtureBytes` (no bytes to compare).
    static let plainFixtures: [String] = manifest.fixtures.filter {
        $0.open == "ok" && $0.extract == "ok" && $0.password == nil
            && Set($0.tags ?? []).isDisjoint(with: ["case-twins", "legacy-encoding", "libarchive-bug"])
    }.map(\.file)

    /// Folders whose fixtures span several volumes: the whole folder is copied.
    private static let volumeFolders: Set<String> = ["multivolume", "third-party/rar-multivolume"]

    /// A workspace in a fresh root; no remembered passwords.
    private static func workspace() -> ShortcutWorkspace {
        var workspace = ShortcutWorkspace()
        workspace.root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShortcutActions-\(UUID().uuidString)", isDirectory: true)
        workspace.rememberedPassword = { _ in nil }
        workspace.heldRuns = ShortcutHeldRuns()
        return workspace
    }

    private static func isSymlink(_ url: URL) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil
    }

    /// Runs `body` with a copy of the fixture (with its other volumes) and a fresh workspace, then removes both.
    private static func withFixture<T>(_ file: String, _ body: (URL, ShortcutWorkspace) async throws -> T)
        async throws -> T {
        let folder = (file as NSString).deletingLastPathComponent
        let archive: URL
        let copy: URL
        if volumeFolders.contains(folder) {
            let folderCopy = try Fixture.copy(folder)
            archive = folderCopy.appendingPathComponent((file as NSString).lastPathComponent)
            copy = folderCopy.deletingLastPathComponent()
        } else {
            archive = try Fixture.copy(file)
            copy = archive.deletingLastPathComponent()
        }
        let workspace = workspace()
        defer {
            try? FileManager.default.removeItem(at: copy)
            try? FileManager.default.removeItem(at: workspace.root)
        }
        return try await body(archive, workspace)
    }

    private static func sha256(_ url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
    }

    private static func children(of folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    private static func item(_ file: String) -> Manifest.Item? {
        manifest.fixtures.first { $0.file == file }
    }

    // MARK: Fixtures

    /// The manifest decodes and lists the plain fixtures: a decode failure can't leave
    /// `extractsFixtureBytes` with no arguments and pass silently.
    @Test(.enabled(if: Fixture.isReadable))
    func manifestListsThePlainFixtures() {
        #expect(Self.plainFixtures.count >= 100)
    }

    /// Every plain fixture extracts with the manifest's bytes; Finder metadata is left out.
    @Test(.enabled(if: Fixture.isReadable), arguments: ShortcutArchiveActionsTests.plainFixtures)
    func extractsFixtureBytes(_ file: String) async throws {
        let fixture = try #require(Self.item(file))
        try await Self.withFixture(file) { archive, workspace in
            let results = try await ShortcutArchiveActions.extract(archive: archive, password: nil, onlyItems: nil,
                                                                   progress: nil, workspace: workspace)
            let runs = Self.children(of: workspace.root)
            // No top-level real item (an empty archive, or only symlinks) hands on nothing: the run is removed.
            if results.isEmpty {
                #expect(runs.isEmpty, "an empty result leaves no run")
                return
            }
            #expect(runs.count == 1, "one run folder")
            let run = workspace.root.appendingPathComponent(try #require(runs.first), isDirectory: true)
            #expect(results.map(\.lastPathComponent).sorted()
                    == Self.children(of: run).filter { !Self.isSymlink(run.appendingPathComponent($0)) })
            #expect(!Self.children(of: run).contains { $0.hasPrefix(".staging-") })
            for entry in fixture.entries ?? [] where entry.symlink == nil {
                let url = run.appendingPathComponent(entry.path)
                if ShortcutArchiveActions.isHidden(entry.path) {
                    #expect(!FileManager.default.fileExists(atPath: url.path), "\(file): \(entry.path) is metadata")
                } else if entry.dir {
                    var isDirectory: ObjCBool = false
                    #expect(FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
                            && isDirectory.boolValue, "\(file): \(entry.path)")
                } else if let sha = entry.sha256 {
                    #expect(try Self.sha256(url) == sha, "\(file): \(entry.path)")
                } else {
                    #expect(FileManager.default.fileExists(atPath: url.path), "\(file): \(entry.path)")
                }
            }
        }
    }

    // MARK: Passwords

    @Test(.enabled(if: Fixture.isReadable))
    func passwordFixtureNeedsAPassword() async throws {
        try await Self.withFixture("zip/aes256.zip") { archive, workspace in
            await #expect(throws: ShortcutActionError.passwordNeeded) {
                try await ShortcutArchiveActions.extract(archive: archive, password: nil, onlyItems: nil,
                                                         progress: nil, workspace: workspace)
            }
            await #expect(throws: ShortcutActionError.passwordNeeded) {
                try await ShortcutArchiveActions.extract(archive: archive, password: "", onlyItems: nil,
                                                         progress: nil, workspace: workspace)
            }
            #expect(Self.children(of: workspace.root).isEmpty)
        }
    }

    @Test(.enabled(if: Fixture.isReadable))
    func passwordFixtureExtractsWithThePassword() async throws {
        let fixture = try #require(Self.item("zip/aes256.zip"))
        try await Self.withFixture("zip/aes256.zip") { archive, workspace in
            let results = try await ShortcutArchiveActions.extract(archive: archive, password: Self.manifest.password,
                                                                   onlyItems: nil, progress: nil, workspace: workspace)
            let run = try #require(results.first).deletingLastPathComponent()
            for entry in fixture.entries ?? [] where !entry.dir {
                #expect(try Self.sha256(run.appendingPathComponent(entry.path)) == entry.sha256, "\(entry.path)")
            }
        }
    }

    @Test(.enabled(if: Fixture.isReadable))
    func wrongPasswordPassesThrough() async throws {
        try await Self.withFixture("zip/aes256.zip") { archive, workspace in
            await #expect(throws: ArchiveError.wrongPassword) {
                try await ShortcutArchiveActions.extract(archive: archive, password: Self.manifest.wrongPassword,
                                                         onlyItems: nil, progress: nil, workspace: workspace)
            }
            #expect(Self.children(of: workspace.root).isEmpty)
        }
    }

    /// A wrong remembered password (none typed) asks for one instead of failing: found while
    /// extracting (zip) or already at open (a 7z with encrypted headers).
    @Test(.enabled(if: Fixture.isReadable), arguments: ["zip/aes256.zip", "7z/encrypted-headers.7z"])
    func wrongRememberedPasswordAsksForOne(_ file: String) async throws {
        try await Self.withFixture(file) { archive, workspace in
            var workspace = workspace
            let wrong = Self.manifest.wrongPassword
            workspace.rememberedPassword = { _ in wrong }
            for typed in [nil, ""] as [String?] {
                await #expect(throws: ShortcutActionError.passwordNeeded) {
                    try await ShortcutArchiveActions.extract(archive: archive, password: typed, onlyItems: nil,
                                                             progress: nil, workspace: workspace)
                }
            }
            #expect(Self.children(of: workspace.root).isEmpty)
        }
    }

    /// A 7z with encrypted headers can't even be listed without a password: the intent asks.
    @Test(.enabled(if: Fixture.isReadable))
    func headerEncrypted7zNeedsAPassword() async throws {
        try await Self.withFixture("7z/encrypted-headers.7z") { archive, workspace in
            await #expect(throws: ShortcutActionError.passwordNeeded) {
                try await ShortcutArchiveActions.extract(archive: archive, password: nil, onlyItems: nil,
                                                         progress: nil, workspace: workspace)
            }
            #expect(Self.children(of: workspace.root).isEmpty)
        }
    }

    /// The Keychain is asked only for the archive's own standardized path.
    @Test(.enabled(if: Fixture.isReadable))
    func rememberedPasswordForTheSamePath() async throws {
        try await Self.withFixture("zip/aes256.zip") { archive, workspace in
            var workspace = workspace
            let expected = archive.standardizedFileURL.path
            let password = Self.manifest.password
            workspace.rememberedPassword = { $0.path == expected ? password : nil }
            let roundabout = archive.deletingLastPathComponent().appendingPathComponent(".")
                .appendingPathComponent(archive.lastPathComponent)
            let results = try await ShortcutArchiveActions.extract(archive: roundabout, password: nil, onlyItems: nil,
                                                                   progress: nil, workspace: workspace)
            #expect(!results.isEmpty)
            workspace.rememberedPassword = { _ in nil }
            #expect(ShortcutArchiveActions.resolvePassword(nil, for: archive, workspace: workspace) == nil)
            #expect(ShortcutArchiveActions.resolvePassword("x", for: archive, workspace: workspace) == "x")
        }
    }

    /// No error text names the password.
    @Test(.enabled(if: Fixture.isReadable))
    func errorsNeverShowThePassword() async throws {
        try await Self.withFixture("zip/aes256.zip") { archive, workspace in
            for password in [nil, Self.manifest.wrongPassword] {
                do {
                    _ = try await ShortcutArchiveActions.extract(archive: archive, password: password, onlyItems: nil,
                                                                 progress: nil, workspace: workspace)
                    Issue.record("extract succeeded without the right password")
                } catch {
                    let texts = [(error as? LocalizedError)?.errorDescription ?? "", error.localizedDescription]
                    #expect(texts[0] != "", "\(type(of: error)) has a description")
                    for text in texts {
                        #expect(!text.contains(Self.manifest.password) && !text.contains(Self.manifest.wrongPassword))
                    }
                }
            }
        }
    }

    // MARK: No partial output

    /// Writes one file, then fails.
    private struct FailingReader: ArchiveReading {
        let url: URL
        var format: ArchiveFormat { .zip }
        var entries: [ArchiveEntry] {
            [ArchiveEntry(path: "a.txt", isDirectory: false, size: 1, compressedSize: 1, modificationDate: nil),
             ArchiveEntry(path: "b.txt", isDirectory: false, size: 1, compressedSize: 1, modificationDate: nil)]
        }
        var isEncrypted: Bool { false }
        func extract(_ paths: [String]?, to directory: URL, progress: ArchiveProgressHandler?) async throws {
            try Data("a".utf8).write(to: directory.appendingPathComponent("a.txt"))
            throw ArchiveError.corrupted("b.txt")
        }
        func extractToTemporaryFile(_ path: String) async throws -> URL { throw ArchiveError.notImplemented }
    }

    @Test func failingEngineLeavesNothing() async throws {
        var workspace = Self.workspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        workspace.open = { url, _ in FailingReader(url: url) }
        let archive = URL(fileURLWithPath: "/nonexistent/x.zip")
        await #expect(throws: ArchiveError.corrupted("b.txt")) {
            try await ShortcutArchiveActions.extract(archive: archive, password: nil, onlyItems: nil,
                                                     progress: nil, workspace: workspace)
        }
        #expect(Self.children(of: workspace.root).isEmpty)
    }

    /// Writes one file, then is cancelled: Swift's `CancellationError` or core's `ArchiveError.cancelled`.
    private struct CancelledReader: ArchiveReading {
        let url: URL
        let throwsCoreError: Bool
        var format: ArchiveFormat { .zip }
        var entries: [ArchiveEntry] {
            [ArchiveEntry(path: "a.txt", isDirectory: false, size: 1, compressedSize: 1, modificationDate: nil),
             ArchiveEntry(path: "b.txt", isDirectory: false, size: 1, compressedSize: 1, modificationDate: nil)]
        }
        var isEncrypted: Bool { false }
        func extract(_ paths: [String]?, to directory: URL, progress: ArchiveProgressHandler?) async throws {
            try Data("a".utf8).write(to: directory.appendingPathComponent("a.txt"))
            if throwsCoreError { throw ArchiveError.cancelled }
            throw CancellationError()
        }
        func extractToTemporaryFile(_ path: String) async throws -> URL { throw ArchiveError.notImplemented }
    }

    @Test(arguments: [false, true])
    func cancelDuringExtractLeavesNothing(_ throwsCoreError: Bool) async throws {
        var workspace = Self.workspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        workspace.open = { url, _ in CancelledReader(url: url, throwsCoreError: throwsCoreError) }
        do {
            _ = try await ShortcutArchiveActions.extract(archive: URL(fileURLWithPath: "/nonexistent/x.zip"),
                                                         password: nil, onlyItems: nil, progress: nil,
                                                         workspace: workspace)
            Issue.record("extract succeeded after a cancel")
        } catch {
            #expect(throwsCoreError ? (error as? ArchiveError) == .cancelled : error is CancellationError,
                    "\(type(of: error))")
        }
        #expect(Self.children(of: workspace.root).isEmpty)
    }

    /// A move out of the staging that fails removes the whole run too.
    @Test(.enabled(if: Fixture.isReadable))
    func failingMoveLeavesNothing() async throws {
        try await Self.withFixture("zip/deflate.zip") { archive, workspace in
            var workspace = workspace
            workspace.fileSystem = ExtractionFileSystem(deviceToken: "test") { _, _, _ in EIO }
            await #expect(throws: (any Error).self) {
                try await ShortcutArchiveActions.extract(archive: archive, password: nil, onlyItems: nil,
                                                         progress: nil, workspace: workspace)
            }
            #expect(Self.children(of: workspace.root).isEmpty)
        }
    }

    // MARK: Only These Items

    @Test(.enabled(if: Fixture.isReadable))
    func onlyItemsExtractsJustThem() async throws {
        let fixture = try #require(Self.item("zip/deflate.zip"))
        let expected = try #require(fixture.entries?.first { $0.path == "docs/readme.md" }?.sha256)
        try await Self.withFixture("zip/deflate.zip") { archive, workspace in
            let results = try await ShortcutArchiveActions.extract(archive: archive, password: nil,
                                                                   onlyItems: ["docs/readme.md"], progress: nil,
                                                                   workspace: workspace)
            let run = try #require(Self.children(of: workspace.root).first)
            let runURL = workspace.root.appendingPathComponent(run, isDirectory: true)
            // The named file itself comes back, not its top-level folder.
            #expect(results.map(\.path) == [runURL.appendingPathComponent("docs/readme.md").path])
            #expect(Self.children(of: runURL) == ["docs"])
            #expect(Self.children(of: runURL.appendingPathComponent("docs")) == ["readme.md"])
            #expect(try Self.sha256(try #require(results.first)) == expected)
            await #expect(throws: ArchiveError.entryNotFound("missing.txt")) {
                try await ShortcutArchiveActions.extract(archive: archive, password: nil, onlyItems: ["missing.txt"],
                                                         progress: nil, workspace: workspace)
            }
        }
    }

    /// A named item is normalized as the engine's paths are: "./", a leading "/" and "//" select the same file.
    @Test(.enabled(if: Fixture.isReadable), arguments: ["./docs/readme.md", "/docs/readme.md", "docs//readme.md"])
    func onlyItemsSpelledLooselySelectTheItem(_ spelling: String) async throws {
        let expected = try #require(Self.item("zip/deflate.zip")?.entries?.first { $0.path == "docs/readme.md" }?.sha256)
        try await Self.withFixture("zip/deflate.zip") { archive, workspace in
            let results = try await ShortcutArchiveActions.extract(archive: archive, password: nil,
                                                                   onlyItems: [spelling], progress: nil,
                                                                   workspace: workspace)
            let run = workspace.root.appendingPathComponent(try #require(Self.children(of: workspace.root).first),
                                                            isDirectory: true)
            #expect(results.map(\.path) == [run.appendingPathComponent("docs/readme.md").path])
            #expect(Self.children(of: run.appendingPathComponent("docs")) == ["readme.md"])
            #expect(try Self.sha256(try #require(results.first)) == expected)
        }
    }

    @Test func namedItemsNormalizeLikeTheEngine() {
        #expect(ShortcutArchiveActions.namedItems(["./docs/readme.md", "/docs/readme.md", "docs//readme.md",
                                                   "docs/", "a/./b/", "a/../b", "/", ".", "", "x\u{0}y"])
                == ["docs/readme.md", "docs/readme.md", "docs/readme.md", "docs", "a/b", "a/b", "xy"])
        #expect(ShortcutArchiveActions.namedItems(["e\u{301}/"]).map { Array($0.unicodeScalars) }
                == [Array("\u{E9}".unicodeScalars)])
        #expect(ShortcutArchiveActions.namedItems(nil).isEmpty)
    }

    /// Named items come back in the given order, each once, folders as directory URLs.
    @Test(.enabled(if: Fixture.isReadable))
    func onlyItemsReturnsTheNamedItemsInOrder() async throws {
        try await Self.withFixture("zip/deflate.zip") { archive, workspace in
            let results = try await ShortcutArchiveActions.extract(
                archive: archive, password: nil, onlyItems: ["hello.txt", "docs/", "hello.txt", "docs/readme.md"],
                progress: nil, workspace: workspace)
            #expect(results.map(\.lastPathComponent) == ["hello.txt", "docs", "readme.md"])
            #expect(results.map(\.hasDirectoryPath) == [false, true, false])
        }
    }

    /// A named `._` file inside `__MACOSX` is extracted and returned, bytes intact.
    @Test(.enabled(if: Fixture.isReadable))
    func onlyItemsExtractsANamedMetadataFile() async throws {
        let path = "__MACOSX/Project/._hello.txt"
        let expected = try #require(Self.item("zip/macos-finder.zip")?.entries?.first { $0.path == path }?.sha256)
        try await Self.withFixture("zip/macos-finder.zip") { archive, workspace in
            let results = try await ShortcutArchiveActions.extract(archive: archive, password: nil, onlyItems: [path],
                                                                   progress: nil, workspace: workspace)
            #expect(results.map(\.lastPathComponent) == ["._hello.txt"])
            #expect(try Self.sha256(try #require(results.first)) == expected)
        }
    }

    /// A finished run is dated when it ends (the workspace's clock), so the sweep counts from then.
    @Test(.enabled(if: Fixture.isReadable))
    func finishedRunIsDatedWhenItEnds() async throws {
        try await Self.withFixture("zip/one-file.zip") { archive, workspace in
            var workspace = workspace
            let end = Date(timeIntervalSince1970: 2_000_000_000)
            workspace.now = { end }
            _ = try await ShortcutArchiveActions.extract(archive: archive, password: nil, onlyItems: nil,
                                                         progress: nil, workspace: workspace)
            let run = workspace.root.appendingPathComponent(try #require(Self.children(of: workspace.root).first))
            let modified = try FileManager.default.attributesOfItem(atPath: run.path)[.modificationDate] as? Date
            #expect(abs((modified ?? .distantPast).timeIntervalSince(end)) < 1)
        }
    }

    /// Metadata stays out of a folder holding some, and comes along when named.
    @Test func planSkipsMetadataUnlessNamed() throws {
        func entry(_ path: String, _ isDirectory: Bool = false) -> ArchiveEntry {
            ArchiveEntry(path: path, isDirectory: isDirectory, size: nil, compressedSize: nil, modificationDate: nil)
        }
        let entries = [entry("d", true), entry("d/a.txt"), entry("d/._a.txt"), entry("e", true), entry("e/b.txt"),
                       entry("__MACOSX", true), entry("__MACOSX/d", true), entry("__MACOSX/d/._a.txt")]
        #expect(try ShortcutArchiveActions.plan(entries, onlyItems: nil)
                == .init(paths: ["d/a.txt", "e"], folders: ["d"]))
        #expect(try ShortcutArchiveActions.plan(entries, onlyItems: ["e"]) == .init(paths: ["e"], folders: []))
        #expect(try ShortcutArchiveActions.plan(entries, onlyItems: ["d"]) == .init(paths: ["d/a.txt"], folders: ["d"]))
        #expect(try ShortcutArchiveActions.plan(entries, onlyItems: ["d/._a.txt"])
                == .init(paths: ["d/._a.txt"], folders: []))
        #expect(try ShortcutArchiveActions.plan(entries, onlyItems: ["__MACOSX"]) == .init(paths: ["__MACOSX"], folders: []))
        #expect(try ShortcutArchiveActions.plan([entry("x"), entry("y", true)], onlyItems: [])
                == .init(paths: nil, folders: []))
    }

    /// Named items match whole names byte for byte: "a" never selects "a\u{301}/x" (another name),
    /// and selects "a/\u{301}b" (a combining mark after the separator).
    @Test func planComparesNamesByScalars() throws {
        func entry(_ path: String) -> ArchiveEntry {
            ArchiveEntry(path: path, isDirectory: false, size: nil, compressedSize: nil, modificationDate: nil)
        }
        let selection = try ShortcutArchiveActions.plan([entry("a\u{301}/x"), entry("a/\u{301}b")], onlyItems: ["a"])
        #expect(selection.folders.isEmpty)
        #expect(selection.paths?.map { Array($0.unicodeScalars) } == [Array("a/\u{301}b".unicodeScalars)])
        #expect(throws: ArchiveError.entryNotFound("a")) {
            try ShortcutArchiveActions.plan([entry("a\u{301}/x")], onlyItems: ["a"])
        }
    }

    // MARK: Split parts

    /// A lone split part still reaches the actions ("com.kernir.archive-volume" conforms to
    /// "public.archive"): listing or extracting it fails with the engine's readable missing-part
    /// error, and leaves nothing behind.
    @Test(.enabled(if: Fixture.isReadable),
          arguments: ["multivolume/s7.7z.001", "multivolume/sz.zip.001", "multivolume/span.z01"])
    func lonePartFailsWithAMissingPartError(_ file: String) async throws {
        let archive = try Fixture.copy(file)
        let workspace = Self.workspace()
        defer {
            try? FileManager.default.removeItem(at: archive.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: workspace.root)
        }
        func expectMissingPart(_ error: any Error) {
            guard let error = error as? ArchiveVolumeError else {
                Issue.record("\(file): \(type(of: error))")
                return
            }
            #expect(error.reason == .missing, "\(file)")
            #expect(error.errorDescription?.isEmpty == false, "\(file)")
        }
        do {
            _ = try await ShortcutArchiveActions.list(archive: archive, password: nil, workspace: workspace)
            Issue.record("\(file): a lone part listed")
        } catch { expectMissingPart(error) }
        do {
            _ = try await ShortcutArchiveActions.extract(archive: archive, password: nil, onlyItems: nil,
                                                         progress: nil, workspace: workspace)
            Issue.record("\(file): a lone part extracted")
        } catch { expectMissingPart(error) }
        #expect(Self.children(of: workspace.root).isEmpty)
        #expect(workspace.heldRuns.count == 0)
    }

    // MARK: Sweep

    /// Stale run folders in root and stale inputs in root/in go; `in` itself, fresh ones and
    /// anything outside root stay.
    @Test func sweepRemovesOnlyStaleRunsAndInputs() throws {
        let parent = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShortcutSweep-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        var workspace = Self.workspace()
        workspace.root = parent.appendingPathComponent("Intents", isDirectory: true)
        let inbox = workspace.root.appendingPathComponent(ShortcutWorkspace.inboxName, isDirectory: true)
        let old = workspace.root.appendingPathComponent("old", isDirectory: true)
        let fresh = workspace.root.appendingPathComponent("fresh", isDirectory: true)
        let oldInput = inbox.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let freshInput = inbox.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let outside = parent.appendingPathComponent("outside", isDirectory: true)
        for folder in [old, fresh, oldInput, freshInput, outside] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: folder.appendingPathComponent("file.txt"))
        }
        let longAgo = Date().addingTimeInterval(-2 * 60 * 60)
        for folder in [old, oldInput, outside, inbox] {  // inbox last: its children's writes date it too
            try FileManager.default.setAttributes([.modificationDate: longAgo], ofItemAtPath: folder.path)
        }
        ShortcutArchiveActions.sweep(workspace: workspace)
        #expect(!FileManager.default.fileExists(atPath: old.path))
        #expect(!FileManager.default.fileExists(atPath: oldInput.path))
        #expect(FileManager.default.fileExists(atPath: inbox.path))
        #expect(FileManager.default.fileExists(atPath: fresh.appendingPathComponent("file.txt").path))
        #expect(FileManager.default.fileExists(atPath: freshInput.appendingPathComponent("file.txt").path))
        #expect(FileManager.default.fileExists(atPath: outside.appendingPathComponent("file.txt").path))
    }

    /// The launch sweep removes a stale run, keeps a fresh one, and does nothing (creates nothing)
    /// when the root doesn't exist. Both runs hold a read-only (0555, with a file) and an unreadable
    /// (0000) subfolder, as a run's extracted read-only tree can: the stale one still goes whole
    /// (the sweep's removal makes such folders writable first), the fresh one stays.
    @Test func sweepAtLaunchSweepsStaleRunsAndSkipsAMissingRoot() async throws {
        let workspace = Self.workspace()
        let old = workspace.root.appendingPathComponent("old", isDirectory: true)
        let fresh = workspace.root.appendingPathComponent("fresh", isDirectory: true)
        let locked = ["readonly", "closed"]
        defer {
            // A failing test must never leave an undeletable folder behind.
            for run in [old, fresh] {
                for name in locked {
                    chmod(run.appendingPathComponent(name, isDirectory: true).path, 0o755)
                }
            }
            try? FileManager.default.removeItem(at: workspace.root)
        }
        await ShortcutArchiveActions.sweepAtLaunch(workspace: workspace).value
        #expect(!FileManager.default.fileExists(atPath: workspace.root.path))

        for run in [old, fresh] {
            try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: run.appendingPathComponent("file.txt"))
            for name in locked {
                let folder = run.appendingPathComponent(name, isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                try Data("x".utf8).write(to: folder.appendingPathComponent("inner.txt"))
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o555],
                                                  ofItemAtPath: run.appendingPathComponent("readonly").path)
            try FileManager.default.setAttributes([.posixPermissions: 0o000],
                                                  ofItemAtPath: run.appendingPathComponent("closed").path)
        }
        // Last: creating the subfolders dated both runs.
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-2 * 60 * 60)],
                                              ofItemAtPath: old.path)
        await ShortcutArchiveActions.sweepAtLaunch(workspace: workspace).value
        #expect(!FileManager.default.fileExists(atPath: old.path))
        #expect(FileManager.default.fileExists(atPath: fresh.appendingPathComponent("file.txt").path))
        #expect(FileManager.default.fileExists(atPath: fresh.appendingPathComponent("readonly").path))
        #expect(FileManager.default.fileExists(atPath: fresh.appendingPathComponent("readonly/inner.txt").path))
        // `closed` (0000) can't be looked into; its own entry existing is all the test can check.
        #expect(FileManager.default.fileExists(atPath: fresh.appendingPathComponent("closed").path))
    }

    /// A run folder still holding a `.staging-*` folder may be a live run past 1 h (only the staging
    /// changes): it stays until 24 h (a crash's leftovers). A finished run (no staging) goes after 1 h.
    @Test func sweepKeepsAStagingRunFor24Hours() throws {
        var workspace = Self.workspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        workspace.now = { Date(timeIntervalSince1970: 2_000_000_000) }
        let now = workspace.now()
        func makeRun(hoursOld hours: Double, staging: Bool) throws -> URL {
            let run = workspace.root.appendingPathComponent(UUID().uuidString, isDirectory: true)
            let inner = staging ? run.appendingPathComponent(".staging-x", isDirectory: true) : run
            try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: inner.appendingPathComponent("file.txt"))
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-hours * 60 * 60)],
                                                  ofItemAtPath: run.path)
            return run
        }
        let live = try makeRun(hoursOld: 2, staging: true)
        let crashed = try makeRun(hoursOld: 25, staging: true)
        let finished = try makeRun(hoursOld: 2, staging: false)
        ShortcutArchiveActions.sweep(workspace: workspace)
        #expect(FileManager.default.fileExists(atPath: live.appendingPathComponent(".staging-x/file.txt").path))
        #expect(!FileManager.default.fileExists(atPath: crashed.path))
        #expect(!FileManager.default.fileExists(atPath: finished.path))
    }

    // MARK: Symlinks and live runs

    /// Symlink entries are never results, whole or named; the real items are.
    @Test(.enabled(if: Fixture.isReadable), arguments: ["zip/symlinks.zip", "tar/links.tar"])
    func symlinksAreNeverResults(_ file: String) async throws {
        try await Self.withFixture(file) { archive, workspace in
            let all = try await ShortcutArchiveActions.extract(archive: archive, password: nil, onlyItems: nil,
                                                               progress: nil, workspace: workspace)
            #expect(!all.contains { Self.isSymlink($0) })
            #expect(Set(all.map(\.lastPathComponent)).isDisjoint(with: ["dangling", "link-to-docs", "link-to-hello"]))
            #expect(all.contains { $0.lastPathComponent == "hello.txt" })
            let named = try await ShortcutArchiveActions.extract(
                archive: archive, password: nil, onlyItems: ["link-to-hello", "hello.txt", "link-to-docs", "dangling"],
                progress: nil, workspace: workspace)
            #expect(named.map(\.lastPathComponent) == ["hello.txt"])
        }
    }

    /// A run whose every result is a symlink (all left out) has nothing to hand on: its folder goes
    /// and its lock isn't held.
    @Test(.enabled(if: Fixture.isReadable), arguments: ["zip/symlinks.zip", "tar/links.tar"])
    func runWithOnlySymlinkResultsLeavesNothing(_ file: String) async throws {
        try await Self.withFixture(file) { archive, workspace in
            let results = try await ShortcutArchiveActions.extract(
                archive: archive, password: nil, onlyItems: ["link-to-hello", "link-to-docs", "dangling"],
                progress: nil, workspace: workspace)
            #expect(results.isEmpty)
            #expect(workspace.heldRuns.count == 0)
            #expect(Self.children(of: workspace.root).isEmpty)
        }
    }

    /// Makes the folder entry "top" a symlink to `outside`, which holds "inner".
    private struct SymlinkReader: ArchiveReading {
        let url: URL
        let outside: URL
        var format: ArchiveFormat { .zip }
        var entries: [ArchiveEntry] {
            [ArchiveEntry(path: "top", isDirectory: true, size: nil, compressedSize: nil, modificationDate: nil),
             ArchiveEntry(path: "top/inner", isDirectory: false, size: 1, compressedSize: 1, modificationDate: nil)]
        }
        var isEncrypted: Bool { false }
        func extract(_ paths: [String]?, to directory: URL, progress: ArchiveProgressHandler?) async throws {
            try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("top"),
                                                       withDestinationURL: outside)
        }
        func extractToTemporaryFile(_ path: String) async throws -> URL { throw ArchiveError.notImplemented }
    }

    /// A named item under a symlinked folder would lead out of the run: it is left out, and the
    /// symlink itself is no result either.
    @Test func namedItemUnderASymlinkIsLeftOut() async throws {
        var workspace = Self.workspace()
        let outside = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShortcutOutside-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: workspace.root)
            try? FileManager.default.removeItem(at: outside)
        }
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: outside.appendingPathComponent("inner"))
        workspace.open = { url, _ in SymlinkReader(url: url, outside: outside) }
        let archive = URL(fileURLWithPath: "/nonexistent/x.zip")
        for onlyItems in [["top/inner"], ["top"], nil] as [[String]?] {
            let results = try await ShortcutArchiveActions.extract(archive: archive, password: nil, onlyItems: onlyItems,
                                                                   progress: nil, workspace: workspace)
            #expect(results.isEmpty, "\(String(describing: onlyItems))")
        }
        #expect(FileManager.default.fileExists(atPath: outside.appendingPathComponent("inner").path))
        #expect(workspace.heldRuns.count == 0, "runs with no results aren't held")
        #expect(Self.children(of: workspace.root).isEmpty, "nor kept")
    }

    /// A folder whose lock someone holds (a live run or input, this process's or another's) stays
    /// whatever its age; unlocked ones as old go.
    @Test func sweepLeavesLockedFolders() throws {
        var workspace = Self.workspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        workspace.now = { now }
        let inbox = workspace.root.appendingPathComponent(ShortcutWorkspace.inboxName, isDirectory: true)
        func make(_ folder: URL, hoursOld hours: Double, staging: Bool = false) throws -> URL {
            let inner = staging ? folder.appendingPathComponent(".staging-x", isDirectory: true) : folder
            try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: inner.appendingPathComponent("file.txt"))
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-hours * 60 * 60)],
                                                  ofItemAtPath: folder.path)
            return folder
        }
        func run() -> URL { workspace.root.appendingPathComponent(UUID().uuidString, isDirectory: true) }
        func input() -> URL { inbox.appendingPathComponent(UUID().uuidString, isDirectory: true) }
        let lockedRun = try make(run(), hoursOld: 2)
        let lockedStaging = try make(run(), hoursOld: 25, staging: true)
        let lockedInput = try make(input(), hoursOld: 2)
        let unlockedRun = try make(run(), hoursOld: 2)
        let unlockedInput = try make(input(), hoursOld: 2)
        let locks = [lockedRun, lockedStaging, lockedInput].compactMap { OpenedFolderLock($0) }
        #expect(locks.count == 3)
        ShortcutArchiveActions.sweep(workspace: workspace)
        withExtendedLifetime(locks) {
            for folder in [lockedRun, lockedInput] {
                #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("file.txt").path))
            }
            #expect(FileManager.default.fileExists(atPath: lockedStaging.appendingPathComponent(".staging-x/file.txt").path))
            #expect(!FileManager.default.fileExists(atPath: unlockedRun.path))
            #expect(!FileManager.default.fileExists(atPath: unlockedInput.path))
        }
    }

    /// A finished run stays locked in this process: a sweep 2 h later leaves its results (a shortcut
    /// still running here may use them); one 25 h later lets go of it and removes it.
    @Test(.enabled(if: Fixture.isReadable))
    func finishedRunIsHeldFor24Hours() async throws {
        try await Self.withFixture("zip/one-file.zip") { archive, workspace in
            var workspace = workspace
            let end = Date(timeIntervalSince1970: 2_000_000_000)
            workspace.now = { end }
            let results = try await ShortcutArchiveActions.extract(archive: archive, password: nil, onlyItems: nil,
                                                                   progress: nil, workspace: workspace)
            #expect(workspace.heldRuns.count == 1)
            var later = workspace
            later.now = { end.addingTimeInterval(2 * 60 * 60) }
            ShortcutArchiveActions.sweep(workspace: later)
            #expect(!results.isEmpty && results.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
            later.now = { end.addingTimeInterval(25 * 60 * 60) }
            ShortcutArchiveActions.sweep(workspace: later)
            #expect(workspace.heldRuns.count == 0)
            #expect(Self.children(of: workspace.root).isEmpty)
        }
    }

    /// A staging folder that can't be removed once the items are in place is logged, not fatal:
    /// the results are returned and the run stays held (the sweep clears the staging later).
    @Test(.enabled(if: Fixture.isReadable))
    func stagingRemovalFailureKeepsTheResults() async throws {
        struct Refused: Error {}
        try await Self.withFixture("zip/one-file.zip") { archive, workspace in
            var workspace = workspace
            workspace.removeItem = { url in
                if url.lastPathComponent.hasPrefix(ShortcutWorkspace.stagingPrefix) { throw Refused() }
                try ExclusiveCopy.removeItem(at: url)
            }
            let results = try await ShortcutArchiveActions.extract(archive: archive, password: nil, onlyItems: nil,
                                                                   progress: nil, workspace: workspace)
            #expect(!results.isEmpty && results.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
            #expect(workspace.heldRuns.count == 1)
            let run = results[0].deletingLastPathComponent()
            #expect(Self.children(of: run).contains { $0.hasPrefix(ShortcutWorkspace.stagingPrefix) })
        }
    }

    /// Writes "a.txt", then runs `sweeper`'s sweep (another action's, its clock 25 h on) while this
    /// run is live, and checks the staged file is still there.
    private struct SweepingReader: ArchiveReading {
        let url: URL
        let sweeper: ShortcutWorkspace
        var format: ArchiveFormat { .zip }
        var entries: [ArchiveEntry] {
            [ArchiveEntry(path: "a.txt", isDirectory: false, size: 1, compressedSize: 1, modificationDate: nil)]
        }
        var isEncrypted: Bool { false }
        func extract(_ paths: [String]?, to directory: URL, progress: ArchiveProgressHandler?) async throws {
            let staged = directory.appendingPathComponent("a.txt")
            try Data("a".utf8).write(to: staged)
            ShortcutArchiveActions.sweep(workspace: sweeper)
            #expect(FileManager.default.fileExists(atPath: staged.path), "the sweep left the live staging")
        }
        func extractToTemporaryFile(_ path: String) async throws -> URL { throw ArchiveError.notImplemented }
    }

    /// A sweep 25 h on, in the middle of a real extract, leaves the live run (locked from its start)
    /// and so its staging and results; a stale unlocked run beside it goes (the sweep did run).
    @Test func sweepDuringALiveExtractLeavesTheRun() async throws {
        var workspace = Self.workspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let stale = workspace.root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: stale.appendingPathComponent("file.txt"))
        var sweeper = workspace
        let later = Date().addingTimeInterval(25 * 60 * 60)
        sweeper.now = { later }
        let lateSweeper = sweeper
        workspace.open = { url, _ in SweepingReader(url: url, sweeper: lateSweeper) }
        let results = try await ShortcutArchiveActions.extract(archive: URL(fileURLWithPath: "/nonexistent/x.zip"),
                                                               password: nil, onlyItems: nil, progress: nil,
                                                               workspace: workspace)
        #expect(!FileManager.default.fileExists(atPath: stale.path))
        #expect(results.map(\.lastPathComponent) == ["a.txt"])
        #expect(try results.map { try Data(contentsOf: $0) } == [Data("a".utf8)])
        #expect(workspace.heldRuns.count == 1)
    }

    /// At most `limit` runs are held: the oldest is let go of first.
    @Test func heldRunsKeepAtMostTheLimit() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShortcutHeld-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let folders = (0..<3).map { root.appendingPathComponent("\($0)", isDirectory: true) }
        let held = ShortcutHeldRuns(limit: 2)
        for folder in folders {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            held.hold(try #require(OpenedFolderLock(folder)), endedAt: Date())
        }
        #expect(held.count == 2)
        #expect(OpenedFolderLock(folders[0]) != nil, "the oldest is let go of")
        #expect(OpenedFolderLock(folders[2]) == nil, "the newest is held")
    }

    // MARK: Progress

    /// The engine's fraction fills the intent's progress in thousandths: clamped, never back.
    @Test func progressFollowsTheFraction() {
        let progress = Progress()
        let reporter = ShortcutProgress(progress)
        #expect(progress.totalUnitCount == 1000)
        #expect(progress.completedUnitCount == 0)
        reporter.handler(0.5, "a.txt")
        #expect(progress.completedUnitCount == 500)
        reporter.handler(0.25, "b.txt")
        #expect(progress.completedUnitCount == 500, "never goes back")
        reporter.handler(.nan, nil)
        #expect(progress.completedUnitCount == 500)
        reporter.handler(2, nil)
        #expect(progress.completedUnitCount == 1000)
        #expect(progress.fractionCompleted == 1)
    }
}
