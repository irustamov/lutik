import Testing
import Foundation
import CryptoKit
@testable import Kernir
import KernirCore

/// An encrypted archive's copy for opening in another app, round-tripped through the engine itself (KernirCore's
/// `Archive.open` and `ArchiveWriter.write`) on its fixtures: the copy holds the decrypted bytes, its edit goes
/// back as one step "Update", a plain save in place keeps the archive's encryption and password, and the
/// plaintext copy goes on close. Skipped where the repository's `Fixtures` folder can't be read (a sandboxed
/// hosted run); the shared harness points `KERNIR_FIXTURES` at it.
/// Serialized: each case makes long synchronous engine calls (7z key derivation on every open and extract) on
/// threads of the cooperative pool, which the rest of a parallel run needs too.
@MainActor @Suite(.serialized, .enabled(if: Fixture.isReadable))
struct OpenedFileEncryptedTests {
    /// One encrypted fixture (Fixtures/manifest.json): its password and the scheme it is encrypted with.
    struct Case: Sendable, CustomTestStringConvertible {
        let file: String
        let password: String
        let encryption: ArchiveEncryption
        /// The names need the password too (7z "Encrypt file names"): open without it throws.
        let hidesNames: Bool
        var testDescription: String { file }
    }

    private nonisolated static let cases = [
        Case(file: "zip/aes256.zip", password: "kernir", encryption: .aes256, hidesNames: false),
        Case(file: "zip/zipcrypto.zip", password: "kernir", encryption: .zipCrypto, hidesNames: false),
        Case(file: "7z/aes-he-pw.7z", password: "pw", encryption: .aes256, hidesNames: true),
    ]

    /// `docs/readme.md` in every fixture of the tree (Fixtures/manifest.json): 52 bytes, this SHA-256.
    private static let readmeSHA256 = "2cc6bec2a0a736ab54b8e3ad5549c13a47cf6bcd50788905aefeb4f82f95872f"

    /// Where this test's copies go: a folder of its own, so a test sees every copy made.
    private let copiesFolder = FileManager.default.temporaryDirectory
        .appendingPathComponent("OpenedFileEncryptedTests-\(UUID().uuidString)", isDirectory: true)

    private static func sha256(of url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
    }

    /// `path` of `reader`, extracted into a fresh folder in `directory`.
    private static func contents(of path: String, in reader: any ArchiveReading, into directory: URL) async throws -> Data {
        let out = directory.appendingPathComponent("out-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try await reader.extract([path], to: out, progress: nil)
        return try Data(contentsOf: out.appendingPathComponent(path))
    }

    /// Opened with its password, a copy of `docs/readme.md` holds the plaintext; another app's edit of it goes back
    /// as one step "Update “readme.md”"; a plain save in place (as ⌘S writes it, with "Exclude Mac metadata" off
    /// and on) keeps the encryption, its scheme (AES stays AES, ZipCrypto stays ZipCrypto: a same-format plain
    /// save keeps the source's scheme) and the password, header encryption included; on close the plaintext copy
    /// and its folder are gone.
    @Test(.timeLimit(.minutes(1)), arguments: cases, [false, true])
    func externalEditRoundTripsAndKeepsTheEncryption(_ fixture: Case, excludesMacMetadata: Bool) async throws {
        let url = try Fixture.copy(fixture.file)
        let directory = url.deletingLastPathComponent()
        defer {
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: copiesFolder)
        }
        let reader = try await Archive.open(at: url, password: fixture.password)
        #expect(reader.encryption == fixture.encryption)
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        let model = ArchiveModel(reader: reader, undoManager: undoManager, openedFiles: OpenedFiles(in: copiesFolder))
        model.password = fixture.password
        defer { model.openedFiles.close(); model.removeTemporaryFiles() }

        // The copy is the decrypted plaintext, in its own folder in the copies folder.
        let copy = try await model.copyForOpening("docs/readme.md")
        let copyFolder = copy.deletingLastPathComponent()
        #expect(copyFolder.deletingLastPathComponent().path == copiesFolder.path)
        #expect(try Self.sha256(of: copy) == Self.readmeSHA256)
        await model.openedFiles.watch(copy, debounce: .seconds(3600)) { _ in false }

        // Another app saves it: one step "Update".
        let edited = Data("edited in another app\n".utf8)
        try edited.write(to: copy)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)],
                                              ofItemAtPath: copy.path)
        let file = try #require(model.openedFiles.files.first(where: { $0.url == copy }))
        #expect(await model.applyWatchedChange(file))
        #expect(undoManager.undoActionName == "Update “readme.md”")
        #expect(model.item(at: "docs/readme.md")?.isPendingAddition == true)
        #expect(model.changedOpenedFiles().isEmpty)
        // Exactly one step: one undo leaves nothing to undo; redo puts the edit back for the save.
        undoManager.undo()
        #expect(!undoManager.canUndo)
        #expect(model.item(at: "docs/readme.md")?.isPendingAddition == false)
        undoManager.redo()
        #expect(model.item(at: "docs/readme.md")?.isPendingAddition == true)

        // A plain save in place.
        #expect(model.saveProblem(as: reader.format, split: false) == nil)
        let options = ArchiveSaveSettings.writeOptions(for: model, defaultExcludesMacMetadata: excludesMacMetadata)
        try await ArchiveWriter.write(source: reader, changes: model.saveChanges(as: reader.format),
                                      format: reader.format, to: url, options: options)
        let saved = try await Archive.open(at: url, password: fixture.password)
        model.didSave(reader: saved)
        #expect(saved.format == reader.format)
        // `encryption` is the strongest scheme across the whole archive (ZipEncryptionProbe), so a ZipCrypto to AES
        // change is caught. One rewritten entry falling back from AES-256 to a weaker scheme in an otherwise-AES
        // archive would not be: the public API has no per-entry scheme.
        #expect(saved.encryption == fixture.encryption)
        #expect(try await Self.contents(of: "docs/readme.md", in: saved, into: directory) == edited)
        #expect(try await Self.contents(of: "hello.txt", in: saved, into: directory).count == 15)
        #expect(FileManager.default.fileExists(atPath: copy.path))
        #expect(model.changedOpenedFiles().isEmpty)

        // Without the password the saved archive still asks for one.
        if fixture.hidesNames {
            await #expect(throws: ArchiveError.passwordRequired) { try await Archive.open(at: url) }
        } else {
            let locked = try await Archive.open(at: url)
            #expect(locked.encryption == fixture.encryption)
            #expect(locked.entries.filter { !$0.isDirectory && ($0.size ?? 0) > 0 }.allSatisfy { $0.isEncrypted })
            await #expect(throws: ArchiveError.passwordRequired) {
                _ = try await Self.contents(of: "docs/readme.md", in: locked, into: directory)
            }
        }

        // Close: the plaintext copy and its folder are gone.
        model.openedFiles.close()
        #expect(!FileManager.default.fileExists(atPath: copy.path))
        #expect(!FileManager.default.fileExists(atPath: copyFolder.path))
    }
}
