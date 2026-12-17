import CryptoKit
import Foundation
import Testing
import KernirCore
@testable import Kernir

/// Shortcuts' Create Archive core (`ShortcutArchiveActions.create`): round trips, the default name,
/// held runs, cancel, no input, encryption. Every test works in a temporary root of its own.
struct ShortcutCreateTests {
    /// A workspace in a fresh root, with its own held runs.
    private static func workspace() -> ShortcutWorkspace {
        var workspace = ShortcutWorkspace()
        workspace.root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShortcutCreate-\(UUID().uuidString)", isDirectory: true)
        workspace.rememberedPassword = { _ in nil }
        workspace.heldRuns = ShortcutHeldRuns()
        return workspace
    }

    /// Two files and a folder (with a file and a `.DS_Store` in it) in a fresh folder; both folders
    /// removed when `body` ends.
    private static func withInputs<T>(_ body: ([URL], ShortcutWorkspace) async throws -> T) async throws -> T {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShortcutCreateIn-\(UUID().uuidString)", isDirectory: true)
        let workspace = workspace()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: workspace.root)
        }
        let docs = folder.appendingPathComponent("docs", isDirectory: true)
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        try Data("alpha".utf8).write(to: folder.appendingPathComponent("a.txt"))
        try Data("beta beta".utf8).write(to: folder.appendingPathComponent("b.md"))
        try Data("inner".utf8).write(to: docs.appendingPathComponent("readme.txt"))
        try Data("finder".utf8).write(to: docs.appendingPathComponent(".DS_Store"))
        let items = [folder.appendingPathComponent("a.txt"), folder.appendingPathComponent("b.md"), docs]
        return try await body(items, workspace)
    }

    private static func children(of folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Each file's path in `archive` → the SHA-256 of its bytes (via KernirCore's reader).
    private static func digests(of archive: URL, password: String? = nil) async throws -> [String: String] {
        let reader = try await Archive.open(at: archive, password: password)
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShortcutCreateOut-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: out) }
        try await reader.extract(nil, to: out, progress: nil)
        var result: [String: String] = [:]
        for entry in reader.entries where !entry.isDirectory {
            result[entry.path] = sha256(try Data(contentsOf: out.appendingPathComponent(entry.path)))
        }
        return result
    }

    private static let expected: [String: String] = [
        "a.txt": sha256(Data("alpha".utf8)),
        "b.md": sha256(Data("beta beta".utf8)),
        "docs/readme.txt": sha256(Data("inner".utf8)),
    ]

    /// Two files and a folder make an archive that re-opens with their paths and bytes; the folder's
    /// `.DS_Store` is left out (as the app's save does).
    @Test(arguments: [ArchiveFormat.zip, .sevenZip, .tarGzip])
    func createsAnArchiveThatReopens(_ format: ArchiveFormat) async throws {
        try await Self.withInputs { items, workspace in
            let archive = try await ShortcutArchiveActions.create(items: items, format: format, name: nil,
                                                                  password: nil, progress: nil, workspace: workspace)
            #expect(archive.lastPathComponent == "Archive." + format.fileExtension)
            #expect(archive.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL.path
                    == workspace.root.standardizedFileURL.path)
            #expect(Self.children(of: archive.deletingLastPathComponent()) == [archive.lastPathComponent],
                    "no staging left in the run")
            #expect(try await Self.digests(of: archive) == Self.expected)
        }
    }

    /// Every writable format round-trips (the AppEnum offers them all).
    @Test(arguments: ArchiveFormat.writable)
    func everyWritableFormatRoundTrips(_ format: ArchiveFormat) async throws {
        try await Self.withInputs { items, workspace in
            let archive = try await ShortcutArchiveActions.create(items: items, format: format, name: "Out",
                                                                  password: nil, progress: nil, workspace: workspace)
            #expect(archive.lastPathComponent == "Out." + format.fileExtension)
            #expect(try await Self.digests(of: archive) == Self.expected)
        }
    }

    /// No name: one item keeps its whole name ("a.txt.zip", "docs.zip"), several make "Archive.zip",
    /// as the app's Compress names them. A typed name gets the format's extension once, loses a
    /// stale archive extension, and can't leave the run ("/" or a leading ".").
    @Test func nameDefaultsAndTypedNames() {
        let file = URL(fileURLWithPath: "/tmp/in/a.txt")
        let folder = URL(fileURLWithPath: "/tmp/in/docs", isDirectory: true)
        func name(_ typed: String?, _ items: [URL], _ format: ArchiveFormat = .zip) -> String {
            ShortcutArchiveActions.archiveName(typed, items: items, format: format)
        }
        #expect(name(nil, [file]) == "a.txt.zip")
        #expect(name(nil, [folder], .sevenZip) == "docs.7z")
        #expect(name(nil, [file, folder]) == CompressPlan.defaultBase + ".zip")
        #expect(name("  ", [file, folder]) == CompressPlan.defaultBase + ".zip")
        #expect(name("Backup", [file]) == "Backup.zip")
        #expect(name("Backup.zip", [file]) == "Backup.zip")
        #expect(name("Backup.tar.gz", [file]) == "Backup.zip")
        #expect(name("Backup", [file], .tarXz) == "Backup.tar.xz")
        #expect(name("../up/x", [file]) == "-up-x.zip")
        #expect(name("...", [file]) == "a.txt.zip")
    }

    /// The finished run is held: a sweep 2 h later leaves the archive, one 25 h later removes it.
    @Test func runIsHeldAndTheSweepLeavesIt() async throws {
        try await Self.withInputs { items, workspace in
            var workspace = workspace
            let end = Date(timeIntervalSince1970: 2_000_000_000)
            workspace.now = { end }
            let archive = try await ShortcutArchiveActions.create(items: items, format: .zip, name: nil,
                                                                  password: nil, progress: nil, workspace: workspace)
            #expect(workspace.heldRuns.count == 1)
            var later = workspace
            later.now = { end.addingTimeInterval(2 * 60 * 60) }
            ShortcutArchiveActions.sweep(workspace: later)
            #expect(FileManager.default.fileExists(atPath: archive.path))
            later.now = { end.addingTimeInterval(25 * 60 * 60) }
            ShortcutArchiveActions.sweep(workspace: later)
            #expect(workspace.heldRuns.count == 0)
            #expect(Self.children(of: workspace.root).isEmpty)
        }
    }

    /// A cancel mid-write leaves no archive and no run, and nothing is held.
    @Test func cancelLeavesNothing() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShortcutCreateCancel-\(UUID().uuidString)", isDirectory: true)
        let workspace = Self.workspace()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: workspace.root)
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let items = try (0..<200).map { index -> URL in
            let url = folder.appendingPathComponent("f\(index).txt")
            try Data(String(repeating: "\(index)", count: 4096).utf8).write(to: url)
            return url
        }
        let task = Task {
            try await ShortcutArchiveActions.create(items: items, format: .zip, name: nil, password: nil,
                                                    progress: { _, _ in
                                                        // The writer reports progress on the calling task.
                                                        withUnsafeCurrentTask { $0?.cancel() }
                                                    }, workspace: workspace)
        }
        do {
            _ = try await task.value
            Issue.record("create succeeded after a cancel")
        } catch {
            #expect((error as? ArchiveError) == .cancelled || error is CancellationError, "\(type(of: error))")
        }
        #expect(Self.children(of: workspace.root).isEmpty)
        #expect(workspace.heldRuns.count == 0)
    }

    /// No items: a clear error of the action's own, and no run.
    @Test func noItemsIsAClearError() async throws {
        let workspace = Self.workspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        await #expect(throws: ShortcutActionError.nothingToArchive) {
            try await ShortcutArchiveActions.create(items: [], format: .zip, name: nil, password: nil,
                                                    progress: nil, workspace: workspace)
        }
        #expect(ShortcutActionError.nothingToArchive.errorDescription?.isEmpty == false)
        #expect(Self.children(of: workspace.root).isEmpty)
    }

    /// The write options: a password picks AES-256 for ZIP and 7z; an empty or missing one leaves the
    /// archive unencrypted (no prompt, no password kept).
    @Test func writeOptionsEncryptOnlyWithAPassword() throws {
        for format in [ArchiveFormat.zip, .sevenZip] {
            let encrypted = try ShortcutArchiveActions.writeOptions(for: format, password: "x")
            #expect(encrypted.encryption == .aes256)
            #expect(encrypted.password == "x")
            for none in [String?.none, ""] {
                let plain = try ShortcutArchiveActions.writeOptions(for: format, password: none)
                #expect(plain.encryption == ArchiveEncryption.none)
                #expect(plain.password == nil)
            }
        }
    }

    /// Inputs with one name (also one that differs only by case or normalization) all reach the
    /// archive: the later ones under Finder-style names, with their own bytes.
    @Test func sameNamedInputsKeepBothEntries() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShortcutCreateSame-\(UUID().uuidString)", isDirectory: true)
        let workspace = Self.workspace()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: workspace.root)
        }
        var items: [URL] = []
        for (directory, name, text) in [("one", "Text.txt", "first"), ("two", "Text.txt", "second"),
                                        ("three", "text.txt", "third")] {
            let parent = folder.appendingPathComponent(directory, isDirectory: true)
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            try Data(text.utf8).write(to: parent.appendingPathComponent(name))
            items.append(parent.appendingPathComponent(name))
        }
        let archive = try await ShortcutArchiveActions.create(items: items, format: .zip, name: nil, password: nil,
                                                              progress: nil, workspace: workspace)
        #expect(try await Self.digests(of: archive) == [
            "Text.txt": Self.sha256(Data("first".utf8)),
            "Text 2.txt": Self.sha256(Data("second".utf8)),
            "text 3.txt": Self.sha256(Data("third".utf8)),
        ])
    }

    /// The Finder-style naming on names alone: the first of a name keeps it (nil), repeats count up
    /// from 2 before the extension, folders and extension-less names take the number at the end, a
    /// name another input already has is skipped, and case or normalization don't tell names apart.
    @Test func repeatedNamesGetNumbers() {
        func names(_ inputs: [(String, Bool)]) -> [String?] {
            ShortcutArchiveActions.distinctNames(inputs.map { (name: $0.0, isDirectory: $0.1) })
        }
        #expect(names([("a.txt", false), ("b.txt", false)]) == [nil, nil])
        #expect(names([("Text.txt", false), ("Text.txt", false), ("Text.txt", false)]) == [nil, "Text 2.txt", "Text 3.txt"])
        #expect(names([("Text.txt", false), ("Text.txt", false), ("Text 2.txt", false)]) == [nil, "Text 3.txt", nil])
        #expect(names([("Text.txt", false), ("TEXT.TXT", false)]) == [nil, "TEXT 2.TXT"])
        // The app's rule: a name ending in a copy number counts on (`ExtractHereNamingTests`).
        #expect(names([("name 2.ext", false), ("name 2.ext", false)]) == [nil, "name 3.ext"])
        #expect(names([("name 2.ext", false), ("name 2.ext", false), ("name 2.ext", false)])
            == [nil, "name 3.ext", "name 4.ext"])
        #expect(names([("Folder", true), ("Folder", true)]) == [nil, "Folder 2"])
        #expect(names([("v1.2", true), ("v1.2", true)]) == [nil, "v1.2 2"])
        #expect(names([("README", false), ("readme", false)]) == [nil, "readme 2"])
        #expect(names([("a.tar.gz", false), ("a.tar.gz", false)]) == [nil, "a.tar 2.gz"])
        #expect(names([(".env", false), (".env", false)]) == [nil, ".env 2"])
        // "é" composed and decomposed are one name.
        #expect(names([("caf\u{E9}.txt", false), ("cafe\u{301}.txt", false)]) == [nil, "cafe\u{301} 2.txt"])
        #expect(names([]) == [])
    }

    /// A name at the 255-byte limit, repeated, loses whole characters from its stem to fit its number
    /// and extension, and stays distinct (also with multi-byte characters).
    @Test func repeatedLongNamesFitTheLimit() throws {
        func names(_ inputs: [(String, Bool)]) -> [String?] {
            ShortcutArchiveActions.distinctNames(inputs.map { (name: $0.0, isDirectory: $0.1) })
        }
        let long = String(repeating: "a", count: 251) + ".ext"
        #expect(long.utf8.count == 255)
        let twice = names([(long, false), (long, false), (long, false)])
        #expect(twice[0] == nil)
        let second = try #require(twice[1]), third = try #require(twice[2])
        #expect(second.hasSuffix(" 2.ext"))
        #expect(third.hasSuffix(" 3.ext"))
        #expect(second.utf8.count <= 255 && third.utf8.count <= 255)
        #expect(second != third)
        // Two-byte characters: the stem is cut at a whole character, never mid-sequence.
        let wide = String(repeating: "\u{E9}", count: 125) + ".ext"  // 250 + 4 = 254 bytes
        let wideSecond = names([(wide, false), (wide, false)])[1]
        #expect(wideSecond?.hasSuffix(" 2.ext") == true)
        #expect((wideSecond?.utf8.count ?? 999) <= 255)
        #expect(wideSecond?.hasPrefix(String(repeating: "\u{E9}", count: 124)) == true)
        // A folder (no extension) too.
        let folder = String(repeating: "d", count: 255)
        let folderSecond = names([(folder, true), (folder, true)])[1]
        #expect(folderSecond == String(repeating: "d", count: 253) + " 2")
        // A huge extension: the stem goes down to one character, then the extension is trimmed.
        for (stem, extBytes) in [("a", 252), ("abcd", 250), ("a", 253)] {
            let name = stem + "." + String(repeating: "x", count: extBytes)
            let result = names([(name, false), (name, false), (name, false)])
            let first = try #require(result[1]), second = try #require(result[2])
            #expect(first.utf8.count <= 255 && second.utf8.count <= 255, "\(stem) + \(extBytes)")
            #expect(first != second && first != name && second != name)
        }
        // A stem of one grapheme cluster of many scalars (an "e" and 130 combining acutes, 262 bytes).
        let cluster = "e" + String(repeating: "\u{301}", count: 130)
        #expect(cluster.count == 1 && cluster.utf8.count > 255)
        for name in [cluster, cluster + ".txt", cluster + "." + String(repeating: "x", count: 250)] {
            let result = names([(name, false), (name, false), (name, false)])
            let first = try #require(result[1]), second = try #require(result[2])
            #expect(first.utf8.count <= 255 && second.utf8.count <= 255)
            #expect(first != second && first != name && second != name)
        }
    }

    /// A staging folder that can't be removed once the archive is in place is logged, not fatal:
    /// the archive is returned and the run stays (the sweep clears the staging later).
    @Test func stagingRemovalFailureKeepsTheArchive() async throws {
        struct Refused: Error {}
        try await Self.withInputs { items, workspace in
            var workspace = workspace
            workspace.removeItem = { url in
                if url.lastPathComponent.hasPrefix(ShortcutWorkspace.stagingPrefix) { throw Refused() }
                try ExclusiveCopy.removeItem(at: url)
            }
            let archive = try await ShortcutArchiveActions.create(items: items, format: .zip, name: nil,
                                                                  password: nil, progress: nil, workspace: workspace)
            #expect(FileManager.default.fileExists(atPath: archive.path))
            #expect(try await Self.digests(of: archive) == Self.expected)
            #expect(workspace.heldRuns.count == 1)
            let run = archive.deletingLastPathComponent()
            #expect(Self.children(of: run).contains { $0.hasPrefix(ShortcutWorkspace.stagingPrefix) })
        }
    }

    /// A top-level link to a folder is named as a folder ("v1.2 2"), and its entry is unchanged.
    @Test func linkedFolderIsNamedAsAFolder() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShortcutCreateLink-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let real = root.appendingPathComponent("real", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        let other = root.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let folder = other.appendingPathComponent("v1.2", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let link = root.appendingPathComponent("v1.2")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        #expect(ShortcutArchiveActions.entryNames(for: [folder, link]) == [nil, "v1.2 2"])
    }

    /// A top-level link, to a file or to a folder, is stored as a link (never followed): the archive
    /// holds the link itself, and extracting it gives back a symlink with the same target, not a copy
    /// of the file or the folder's content.
    @Test func topLevelSymlinksAreStoredNotFollowed() async throws {
        let input = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShortcutCreateSym-\(UUID().uuidString)", isDirectory: true)
        let workspace = Self.workspace()
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShortcutCreateSymOut-\(UUID().uuidString)", isDirectory: true)
        defer {
            for url in [input, workspace.root, out] { try? FileManager.default.removeItem(at: url) }
        }
        let fm = FileManager.default
        let folder = input.appendingPathComponent("realfolder", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("inner".utf8).write(to: folder.appendingPathComponent("inner.txt"))
        let file = input.appendingPathComponent("real.txt")
        try Data("content".utf8).write(to: file)
        let fileLink = input.appendingPathComponent("filelink")
        let folderLink = input.appendingPathComponent("folderlink")
        try fm.createSymbolicLink(atPath: fileLink.path, withDestinationPath: "real.txt")
        try fm.createSymbolicLink(atPath: folderLink.path, withDestinationPath: "realfolder")

        let archive = try await ShortcutArchiveActions.create(items: [fileLink, folderLink], format: .tar, name: nil,
                                                              password: nil, progress: nil, workspace: workspace)
        let reader = try await Archive.open(at: archive)
        // Followed, the folder link would list as a folder with its content.
        #expect(Set(reader.entries.map(\.path)) == ["filelink", "folderlink"])
        try fm.createDirectory(at: out, withIntermediateDirectories: true)
        try await reader.extract(nil, to: out, progress: nil)
        #expect(try fm.destinationOfSymbolicLink(atPath: out.appendingPathComponent("filelink").path) == "real.txt")
        #expect(try fm.destinationOfSymbolicLink(atPath: out.appendingPathComponent("folderlink").path) == "realfolder")
    }

    /// A password makes a 7z AES-256 archive that needs it to list; a format with no encryption
    /// refuses a password instead of dropping it; no run is left.
    @Test func passwordEncryptsAndTarRefusesIt() async throws {
        try await Self.withInputs { items, workspace in
            let archive = try await ShortcutArchiveActions.create(items: items, format: .sevenZip, name: nil,
                                                                  password: "s3cret", progress: nil, workspace: workspace)
            await #expect(throws: ArchiveError.passwordRequired) { try await Archive.open(at: archive) }
            #expect(try await Self.digests(of: archive, password: "s3cret") == Self.expected)
            let zip = try await ShortcutArchiveActions.create(items: items, format: .zip, name: nil,
                                                              password: "s3cret", progress: nil, workspace: workspace)
            #expect(try await Archive.open(at: zip, password: "s3cret").isEncrypted)
            let runs = Self.children(of: workspace.root)
            await #expect(throws: ArchiveError.unsupportedEncryption(.tar)) {
                try await ShortcutArchiveActions.create(items: items, format: .tar, name: nil, password: "s3cret",
                                                        progress: nil, workspace: workspace)
            }
            #expect(Self.children(of: workspace.root) == runs)
        }
    }
}
