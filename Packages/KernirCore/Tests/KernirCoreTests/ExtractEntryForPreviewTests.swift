import Foundation
import Testing
import CLibArchive
@testable import KernirCore

/// `Archive.extractEntryForPreview`: one capped pass, atomic output, nothing partial left behind. Every input is
/// written here with libarchive's writer and stays small (the largest decodes 8 MiB of zeros).
@Suite("Archive.extractEntryForPreview", .timeLimit(.minutes(3)))
struct ExtractEntryForPreviewTests {
    struct Item {
        let path: String
        var data: [UInt8] = []
        var type: mode_t = mode_t(S_IFREG)
    }

    /// Writes `items` with libarchive: `kind` is zip, tar, tar.gz, 7z or gz (raw: one item, its name unused).
    static func archive(_ items: [Item], kind: String, name: String? = nil) -> URL {
        let url = Fixtures.tempDir().appendingPathComponent(name ?? "a.\(kind)")
        withUTF8CType {
            let a = archive_write_new()
            defer { archive_write_free(a) }
            switch kind {
            case "zip": #expect(archive_write_set_format_zip(a) == ARCHIVE_OK)
            case "7z": #expect(archive_write_set_format_7zip(a) == ARCHIVE_OK)
            case "gz":
                #expect(archive_write_set_format_raw(a) == ARCHIVE_OK)
                #expect(archive_write_add_filter_gzip(a) == ARCHIVE_OK)
            default:
                #expect(archive_write_set_format_pax_restricted(a) == ARCHIVE_OK)
                if kind == "tar.gz" { #expect(archive_write_add_filter_gzip(a) == ARCHIVE_OK) }
            }
            #expect(archive_write_open_filename(a, url.path) == ARCHIVE_OK)
            for item in items {
                let e = archive_entry_new()
                defer { archive_entry_free(e) }
                archive_entry_copy_pathname(e, item.path)
                archive_entry_set_filetype(e, UInt32(item.type))
                archive_entry_set_perm(e, 0o644)
                archive_entry_set_size(e, Int64(item.data.count))
                #expect(archive_write_header(a, e) == ARCHIVE_OK)
                if !item.data.isEmpty {
                    #expect(item.data.withUnsafeBytes { archive_write_data(a, $0.baseAddress, $0.count) }
                            == item.data.count)
                }
            }
            #expect(archive_write_close(a) == ARCHIVE_OK)
        }
        return url
    }

    static func pattern(_ count: Int, seed: UInt8 = 1) -> [UInt8] {
        (0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ Int(seed)) }
    }

    /// A fresh, empty folder for the output, so "nothing left behind" means "the folder is still empty".
    static func outDir() -> URL { Fixtures.tempDir().appendingPathComponent("out-\(UUID().uuidString)") }

    static func contents(_ dir: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
    }

    static func extract(_ url: URL, _ path: String, to dest: URL, maxBytes: Int64 = 1 << 20,
                        password: String? = nil) async throws {
        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try await Archive.extractEntryForPreview(at: url, password: password, path: path, to: dest,
                                                 maxBytes: maxBytes)
    }

    @Test(arguments: ["zip", "tar", "tar.gz", "7z"])
    func extractsTheEntryBytes(kind: String) async throws {
        let want = Self.pattern(200_000, seed: 3)
        let url = Self.archive([Item(path: "x.txt", data: Self.pattern(5000)), Item(path: "d/", type: mode_t(S_IFDIR)),
                                Item(path: "d/inner.zip", data: want), Item(path: "z.txt", data: [9])], kind: kind)
        let dest = Self.outDir().appendingPathComponent("inner.zip")
        try await Self.extract(url, "d/inner.zip", to: dest)
        #expect(try [UInt8](Data(contentsOf: dest)) == want)
        #expect(Self.contents(dest.deletingLastPathComponent()) == ["inner.zip"])
    }

    @Test func rawSingleStreamIsItsOwnEntry() async throws {
        let want = Self.pattern(70_000)
        let url = Self.archive([Item(path: "ignored", data: want)], kind: "gz", name: "a.zip.gz")
        let dest = Self.outDir().appendingPathComponent("a.zip")
        try await Self.extract(url, "a.zip", to: dest)
        #expect(try [UInt8](Data(contentsOf: dest)) == want)
    }

    @Test func pathIsNormalizedLikeTheListing() async throws {
        let url = Self.archive([Item(path: "./d//f.bin", data: [1, 2, 3])], kind: "tar")
        let dest = Self.outDir().appendingPathComponent("f.bin")
        try await Self.extract(url, "d/f.bin", to: dest)
        #expect(try [UInt8](Data(contentsOf: dest)) == [1, 2, 3])
    }

    @Test func firstMatchWins() async throws {
        let url = Self.archive([Item(path: "f.bin", data: [1]), Item(path: "f.bin", data: [2, 2])], kind: "tar")
        let dest = Self.outDir().appendingPathComponent("f.bin")
        try await Self.extract(url, "f.bin", to: dest)
        #expect(try [UInt8](Data(contentsOf: dest)) == [1])
    }

    @Test func missingEntryAndFolderAreNotFound() async throws {
        let url = Self.archive([Item(path: "d/", type: mode_t(S_IFDIR)), Item(path: "d/f", data: [1])], kind: "zip")
        let dest = Self.outDir().appendingPathComponent("out")
        await #expect(throws: ArchiveError.entryNotFound("nope")) { try await Self.extract(url, "nope", to: dest) }
        await #expect(throws: ArchiveError.entryNotFound("d")) { try await Self.extract(url, "d", to: dest) }
        #expect(Self.contents(dest.deletingLastPathComponent()).isEmpty)
    }

    @Test(arguments: ["zip", "tar.gz"])
    func outputOverTheCapLeavesNothing(kind: String) async throws {
        let url = Self.archive([Item(path: "big.bin", data: Self.pattern(300_000))], kind: kind)
        let dest = Self.outDir().appendingPathComponent("big.bin")
        await #expect(throws: ArchiveNestingError(limit: .extractedBytes)) {
            try await Self.extract(url, "big.bin", to: dest, maxBytes: 100_000)
        }
        #expect(Self.contents(dest.deletingLastPathComponent()).isEmpty)
        // Exactly at the cap is fine.
        try await Self.extract(url, "big.bin", to: dest, maxBytes: 300_000)
        #expect(try Data(contentsOf: dest).count == 300_000)
    }

    @Test func skippedDataCountsAgainstTheBudget() async throws {
        // 8 MiB of zeros ahead of a 10-byte target: a 1 MiB cap allows 4 MiB of decoding in all.
        let url = Self.archive([Item(path: "zeros.bin", data: [UInt8](repeating: 0, count: 8 << 20)),
                                Item(path: "small.txt", data: Self.pattern(10))], kind: "tar.gz")
        let dest = Self.outDir().appendingPathComponent("small.txt")
        await #expect(throws: ArchiveNestingError(limit: .extractedBytes)) {
            try await Self.extract(url, "small.txt", to: dest, maxBytes: 1 << 20)
        }
        #expect(Self.contents(dest.deletingLastPathComponent()).isEmpty)
        // 3 MiB allows 12 MiB: the same target is reached.
        try await Self.extract(url, "small.txt", to: dest, maxBytes: 3 << 20)
        #expect(try [UInt8](Data(contentsOf: dest)) == Self.pattern(10))
    }

    @Test func symlinkAtTheDestinationIsRefused() async throws {
        let url = Self.archive([Item(path: "f.bin", data: [1, 2])], kind: "zip")
        let dir = Self.outDir()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let victim = dir.appendingPathComponent("victim")
        try Data("keep".utf8).write(to: victim)
        let dest = dir.appendingPathComponent("f.bin")
        try FileManager.default.createSymbolicLink(at: dest, withDestinationURL: victim)
        await #expect(throws: ArchiveError.self) { try await Self.extract(url, "f.bin", to: dest) }
        #expect(try Data(contentsOf: victim) == Data("keep".utf8))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: dest.path) == victim.path)
        #expect(Self.contents(dir) == ["f.bin", "victim"])
    }

    @Test func missingParentFolderIsRefused() async throws {
        let url = Self.archive([Item(path: "f.bin", data: [1])], kind: "zip")
        let dest = Self.outDir().appendingPathComponent("nope/f.bin")
        await #expect(throws: ArchiveError.self) {
            try await Archive.extractEntryForPreview(at: url, path: "f.bin", to: dest, maxBytes: 10)
        }
        #expect(!FileManager.default.fileExists(atPath: dest.deletingLastPathComponent().path))
    }

    @Test func cancellationMidWriteLeavesNothing() async throws {
        let url = Self.archive([Item(path: "f.bin", data: Self.pattern(1 << 20))], kind: "tar")
        let dir = Self.outDir()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent("f.bin")
        var blocks = 0
        #expect(throws: ArchiveError.cancelled) {
            try LibArchiveReader.extractEntryForPreview(
                at: url, password: nil, path: "f.bin", to: dest, maxBytes: 1 << 20,
                afterOutputBlock: {
                    blocks += 1
                    withUnsafeCurrentTask { $0?.cancel() }
                })
        }
        #expect(blocks == 1)
        #expect(Self.contents(dir).isEmpty)
    }

    @Test func lowFreeSpaceIsRefusedBeforeWriting() async throws {
        let url = Self.archive([Item(path: "f.bin", data: [1, 2, 3])], kind: "zip")
        let dir = Self.outDir()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent("f.bin")
        let margin = LibArchiveReader.previewFreeSpaceMargin
        // Short by one byte: its own error, with what was needed and what the volume had.
        #expect(throws: ArchiveSpaceError(needed: margin + 1000, available: margin + 999)) {
            try LibArchiveReader.extractEntryForPreview(at: url, password: nil, path: "f.bin", to: dest,
                                                        maxBytes: 1000, availableCapacity: { _ in margin + 999 })
        }
        // A free space that can't be read stays `.io`.
        do {
            try LibArchiveReader.extractEntryForPreview(at: url, password: nil, path: "f.bin", to: dest,
                                                        maxBytes: 1000, availableCapacity: { _ in nil })
            Issue.record("an unreadable free space must throw")
        } catch ArchiveError.io {
        } catch {
            Issue.record("unexpected \(error)")
        }
        #expect(Self.contents(dir).isEmpty)
        try LibArchiveReader.extractEntryForPreview(at: url, password: nil, path: "f.bin", to: dest,
                                                    maxBytes: 1000, availableCapacity: { _ in margin + 1000 })
        #expect(try [UInt8](Data(contentsOf: dest)) == [1, 2, 3])
    }

    /// The public call on the real volume: no volume has the clamped `Int64.max` plus the margin, so it throws
    /// `ArchiveSpaceError` before reading or writing anything.
    @Test func moreThanTheRealFreeSpaceThrowsSpaceError() async throws {
        let url = Self.archive([Item(path: "f.bin", data: [1, 2, 3])], kind: "zip")
        let dir = Self.outDir()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let margin = LibArchiveReader.previewFreeSpaceMargin
        let needed = (Int64.max - margin) / LibArchiveReader.previewDecodeFactor + margin
        do {
            try await Archive.extractEntryForPreview(at: url, path: "f.bin", to: dir.appendingPathComponent("f.bin"),
                                                     maxBytes: .max)
            Issue.record("no volume has \(needed) bytes free")
        } catch let error as ArchiveSpaceError {
            #expect(error.needed == needed)
            #expect(error.available > 0 && error.available < needed)
        }
        #expect(Self.contents(dir).isEmpty)
    }

    @Test func passwordErrorsMapAsUsual() async throws {
        // libarchive's writer here has no ZipCrypto (its option is refused), so Info-ZIP writes it.
        let dir = Fixtures.tempDir()
        Fixtures.makeFiles(["f.bin": Data(Self.pattern(1000))], in: dir)
        try Fixtures.run("/usr/bin/zip", ["-q", "-P", "right", "e.zip", "f.bin"], cwd: dir)
        let url = dir.appendingPathComponent("e.zip")
        // ZipCrypto's 12-byte header is random, so 1 wrong password in 256 passes its check byte and decodes garbage
        // (damage, not a wrong password). Use a wrong password verified to fail the check on this archive.
        func failsCheck(_ pw: String) throws -> Bool {
            let s = try ReadSession(url: url, password: pw)
            guard try s.nextHeader() != nil else { return false }
            do { _ = try s.readBlock(); return false } catch {
                if case .corrupted(let m) = error, m.lowercased().contains("passphrase") { return true }
                return false
            }
        }
        var wrong: String?
        for i in 0..<1000 where try failsCheck("wrong\(i)") { wrong = "wrong\(i)"; break }
        let wrongPassword = try #require(wrong)
        let dest = Self.outDir().appendingPathComponent("f.bin")
        await #expect(throws: ArchiveError.passwordRequired) { try await Self.extract(url, "f.bin", to: dest) }
        await #expect(throws: ArchiveError.wrongPassword) {
            try await Self.extract(url, "f.bin", to: dest, password: wrongPassword)
        }
        #expect(Self.contents(dest.deletingLastPathComponent()).isEmpty)
        try await Self.extract(url, "f.bin", to: dest, password: "right")
        #expect(try [UInt8](Data(contentsOf: dest)) == Self.pattern(1000))
    }

    // MARK: - Edge cases: zip records, folders, links

    static func le16(_ v: Int) -> [UInt8] { [UInt8(v & 0xff), UInt8((v >> 8) & 0xff)] }
    static func le32(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8((v >> (8 * $0)) & 0xff) } }

    /// A local file header (no extra field) for a zip with no central directory and no end record.
    static func localHeader(_ name: String, flags: Int, method: Int, crc: UInt32, csize: Int, usize: Int) -> [UInt8] {
        le32(0x04034b50) + le16(20) + le16(flags) + le16(method) + le16(0) + le16(0) + le32(crc)
            + le32(UInt32(csize)) + le32(UInt32(usize)) + le16(name.utf8.count) + le16(0) + Array(name.utf8)
    }

    /// A streaming zip (local headers only, no end record), so libarchive's streaming reader takes it: "dir/" holds
    /// `zeros` deflated, its sizes in a data descriptor (unknown at the header), then a stored "small.txt".
    static func streamingZipWithDataInFolder(zeros: Int) throws -> URL {
        let raw = Data(count: zeros)
        let deflated = [UInt8](try (raw as NSData).compressed(using: .zlib) as Data)
        let small = pattern(10)
        var z = localHeader("dir/", flags: 0x08, method: 8, crc: 0, csize: 0, usize: 0)
        z += deflated
        z += le32(0x08074b50) + le32(SyntheticZip.crc32([UInt8](raw))) + le32(UInt32(deflated.count))
            + le32(UInt32(zeros))
        z += localHeader("small.txt", flags: 0, method: 0, crc: SyntheticZip.crc32(small), csize: 10, usize: 10)
        z += small
        let url = Fixtures.tempDir().appendingPathComponent("s.zip")
        try Data(z).write(to: url)
        return url
    }

    @Test func dataInAStreamingZipFolderCountsAgainstTheBudget() async throws {
        // 8 MiB of zeros deflate to a few KiB; skipping the folder decodes all of it.
        let url = try Self.streamingZipWithDataInFolder(zeros: 8 << 20)
        let dest = Self.outDir().appendingPathComponent("small.txt")
        await #expect(throws: ArchiveNestingError(limit: .extractedBytes)) {
            try await Self.extract(url, "small.txt", to: dest, maxBytes: 64 << 10)
        }
        #expect(Self.contents(dest.deletingLastPathComponent()).isEmpty)
    }

    @Test func rawStreamWithAnotherNameIsNotFoundWithoutDecoding() async throws {
        // Not zeros: a gz of zeros is bid as an empty tar (see below); a repeated non-zero pattern stays raw.
        let data = [UInt8](String(repeating: "abcdefgh", count: 1 << 20).utf8)
        let url = Self.archive([Item(path: "ignored", data: data)], kind: "gz", name: "a.zip.gz")
        let dest = Self.outDir().appendingPathComponent("b.zip")
        await #expect(throws: ArchiveError.entryNotFound("b.zip")) {
            try await Self.extract(url, "b.zip", to: dest, maxBytes: 1 << 20)
        }
    }

    @Test func gzOfZerosIsAnEmptyTarWhoseDrainIsBounded() async throws {
        // 8 MiB of zeros through gzip bids as an empty tar, and patch 0006 drains the rest of the stream at its
        // end: that drain decodes inside `nextHeader` and is held to 4 x maxBytes like any other decode.
        let url = Self.archive([Item(path: "ignored", data: [UInt8](repeating: 0, count: 8 << 20))], kind: "gz",
                               name: "a.zip.gz")
        let dest = Self.outDir().appendingPathComponent("b.zip")
        await #expect(throws: ArchiveNestingError(limit: .extractedBytes)) {
            try await Self.extract(url, "b.zip", to: dest, maxBytes: 1 << 20)
        }
        #expect(Self.contents(dest.deletingLastPathComponent()).isEmpty)
    }

    @Test func sparseTrailingHoleKeepsTheDeclaredLength() async throws {
        // GNU sparse 1.0 (pax): 4 KiB of data, then a hole to 512 KiB, which has no data block.
        let size = 512 << 10
        var want = [UInt8](repeating: 0, count: size)
        want.replaceSubrange(0..<4096, with: Self.pattern(4096))
        let url = Fixtures.tempDir().appendingPathComponent("s.tar")
        withUTF8CType {
            let a = archive_write_new()
            defer { archive_write_free(a) }
            #expect(archive_write_set_format_pax_restricted(a) == ARCHIVE_OK)
            #expect(archive_write_open_filename(a, url.path) == ARCHIVE_OK)
            let e = archive_entry_new()
            defer { archive_entry_free(e) }
            archive_entry_copy_pathname(e, "s.bin")
            archive_entry_set_filetype(e, UInt32(S_IFREG))
            archive_entry_set_perm(e, 0o644)
            archive_entry_set_size(e, Int64(size))
            archive_entry_sparse_add_entry(e, 0, 4096)
            #expect(archive_write_header(a, e) == ARCHIVE_OK)
            #expect(want.withUnsafeBytes { archive_write_data(a, $0.baseAddress, $0.count) } == size)
            #expect(archive_write_close(a) == ARCHIVE_OK)
        }
        #expect(try Data(contentsOf: url).count < 64 << 10, "the hole is not stored")
        let dest = Self.outDir().appendingPathComponent("s.bin")
        try await Self.extract(url, "s.bin", to: dest, maxBytes: Int64(size))
        #expect(try [UInt8](Data(contentsOf: dest)) == want)
    }

    @Test func declaredSizeOverTheCapIsRefusedBeforeDecoding() async throws {
        let url = Self.archive([Item(path: "big.bin", data: Self.pattern(300_000))], kind: "tar")
        let dir = Self.outDir()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var blocks = 0
        #expect(throws: ArchiveNestingError(limit: .extractedBytes)) {
            try LibArchiveReader.extractEntryForPreview(at: url, password: nil, path: "big.bin",
                                                        to: dir.appendingPathComponent("big.bin"), maxBytes: 100_000,
                                                        afterOutputBlock: { blocks += 1 })
        }
        #expect(blocks == 0)
        #expect(Self.contents(dir).isEmpty)
    }

    @Test func newcHardlinkCarriesTheDataOnItsLastLink() async throws {
        let want = Self.pattern(3000, seed: 7)
        let url = Fixtures.tempDir().appendingPathComponent("l.cpio")
        withUTF8CType {
            let a = archive_write_new()
            defer { archive_write_free(a) }
            #expect(archive_write_set_format_cpio_newc(a) == ARCHIVE_OK)
            #expect(archive_write_open_filename(a, url.path) == ARCHIVE_OK)
            // As newc writers lay out a file with two links: the first empty, the data on the last.
            for (path, data) in [("first", [UInt8]()), ("last", want)] {
                let e = archive_entry_new()
                defer { archive_entry_free(e) }
                archive_entry_copy_pathname(e, path)
                archive_entry_set_filetype(e, UInt32(S_IFREG))
                archive_entry_set_perm(e, 0o644)
                archive_entry_set_dev(e, 1)
                archive_entry_set_ino64(e, 42)
                archive_entry_set_nlink(e, 2)
                archive_entry_set_size(e, Int64(data.count))
                #expect(archive_write_header(a, e) == ARCHIVE_OK)
                if !data.isEmpty {
                    #expect(data.withUnsafeBytes { archive_write_data(a, $0.baseAddress, $0.count) } == data.count)
                }
            }
            #expect(archive_write_close(a) == ARCHIVE_OK)
        }
        let dest = Self.outDir().appendingPathComponent("last")
        try await Self.extract(url, "last", to: dest)
        #expect(try [UInt8](Data(contentsOf: dest)) == want)
    }

    @Test func maxBytesEdgesNeverOverflow() async throws {
        let url = Self.archive([Item(path: "f.bin", data: [1, 2, 3]), Item(path: "e.bin")], kind: "zip")
        let dir = Self.outDir()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent("f.bin")
        // Int64.max is clamped, not overflowed: with room enough it extracts.
        try LibArchiveReader.extractEntryForPreview(at: url, password: nil, path: "f.bin", to: dest,
                                                    maxBytes: .max, availableCapacity: { _ in .max })
        #expect(try [UInt8](Data(contentsOf: dest)) == [1, 2, 3])
        // 0 and below: no byte may be written, an empty entry still extracts.
        for cap: Int64 in [0, -1, .min] {
            let out = dir.appendingPathComponent("cap\(cap)")
            #expect(throws: ArchiveNestingError(limit: .extractedBytes)) {
                try LibArchiveReader.extractEntryForPreview(at: url, password: nil, path: "f.bin", to: out,
                                                            maxBytes: cap)
            }
            try LibArchiveReader.extractEntryForPreview(at: url, password: nil, path: "e.bin", to: out, maxBytes: cap)
            #expect(try Data(contentsOf: out).isEmpty)
        }
    }

    @Test func uncompressedTarSkipsAreNotCharged() async throws {
        // 2 MiB ahead of the target in a plain tar: skipped by seeking, so a 64 KiB cap (256 KiB budget) still reaches it.
        let url = Self.archive([Item(path: "big.bin", data: Self.pattern(2 << 20)),
                                Item(path: "small.txt", data: Self.pattern(10))], kind: "tar")
        let dest = Self.outDir().appendingPathComponent("small.txt")
        try await Self.extract(url, "small.txt", to: dest, maxBytes: 64 << 10)
        #expect(try [UInt8](Data(contentsOf: dest)) == Self.pattern(10))
    }

    // MARK: - More edge cases: RAR5, streaming zip, decode budget

    @Test func rar5FolderAndSymlinkBeforeTheTargetPreview() async throws {
        // rar5-symlink.rar (non-solid, stored) reordered so the folder "dir" and the links come before "file.txt";
        // block offsets: main 8, file.txt 23 (data 58..<63), symlink.txt 63, dirlink 113, dir 154, end 182.
        let d = [UInt8](try Data(contentsOf: ReaderListingTests.fixture("third-party/rar/rar5-symlink.rar")))
        try #require(d.count == 190)
        let reordered = Array(d[0..<23] + d[154..<182] + d[63..<154] + d[23..<63] + d[182..<190])
        let url = Fixtures.tempDir().appendingPathComponent("r.rar")
        try Data(reordered).write(to: url)
        let dest = Self.outDir().appendingPathComponent("file.txt")
        try await Self.extract(url, "file.txt", to: dest)
        #expect(try [UInt8](Data(contentsOf: dest)) == Array(d[58..<63]))
    }

    /// The 0x6c78 extra field marking a Unix symlink (version made by: Unix, external attributes 0120777).
    static let symlinkExtra: [UInt8] = le16(0x6c78) + le16(7) + [0x05] + le16(0x031E) + le32(0o120777 << 16)

    static func streamingZipLocal(_ name: String, flags: Int, method: Int, crc: UInt32, csize: Int, usize: Int,
                                  extra: [UInt8] = []) -> [UInt8] {
        le32(0x04034b50) + le16(20) + le16(flags) + le16(method) + le16(0) + le16(0) + le32(crc)
            + le32(UInt32(csize)) + le32(UInt32(usize)) + le16(name.utf8.count) + le16(extra.count)
            + Array(name.utf8) + extra
    }

    @Test(arguments: ["folder", "symlink"])
    func streamingZipNonRegularBeforeTheTargetIsRefused(kind: String) async throws {
        let small = Self.pattern(10)
        var z: [UInt8] = []
        if kind == "folder" {
            // Data descriptor flag, deflate, compressed size 0 and size 1: libarchive decodes the body in `nextHeader`.
            let raw = Data(count: 8 << 20)
            let deflated = [UInt8](try (raw as NSData).compressed(using: .zlib) as Data)
            z += Self.streamingZipLocal("dir/", flags: 0x08, method: 8, crc: 0, csize: 0, usize: 1)
            z += deflated + Self.le32(0x08074b50) + Self.le32(SyntheticZip.crc32([UInt8](raw)))
                + Self.le32(UInt32(deflated.count)) + Self.le32(UInt32(raw.count))
        } else {
            let target = Array("small.txt".utf8)
            let deflated = [UInt8](try (Data(target) as NSData).compressed(using: .zlib) as Data)
            z += Self.streamingZipLocal("link", flags: 0, method: 8, crc: SyntheticZip.crc32(target),
                                        csize: deflated.count, usize: target.count, extra: Self.symlinkExtra)
            z += deflated
        }
        z += Self.streamingZipLocal("small.txt", flags: 0, method: 0, crc: SyntheticZip.crc32(small), csize: 10,
                                    usize: 10)
        z += small
        let url = Fixtures.tempDir().appendingPathComponent("s.zip")
        try Data(z).write(to: url)
        let dest = Self.outDir().appendingPathComponent("small.txt")
        await #expect(throws: ArchiveNestingError(limit: .extractedBytes)) {
            try await Self.extract(url, "small.txt", to: dest, maxBytes: 64 << 10)
        }
        #expect(Self.contents(dest.deletingLastPathComponent()).isEmpty)
    }

    /// A 512-byte ustar header (magic "ustar", version "00"), checksum computed.
    static func ustarHeader(_ name: String, size: Int, type: Character, link: String = "") -> [UInt8] {
        var h = [UInt8](repeating: 0, count: 512)
        func put(_ at: Int, _ bytes: [UInt8]) { h.replaceSubrange(at..<(at + bytes.count), with: bytes) }
        func octal(_ v: Int, _ width: Int) -> [UInt8] {
            Array(String(v, radix: 8).leftPadding(width - 1).utf8) + [0]
        }
        put(0, Array(name.utf8)); put(100, octal(0o644, 8)); put(108, octal(0, 8)); put(116, octal(0, 8))
        put(124, octal(size, 12)); put(136, octal(0, 12)); put(156, [type.asciiValue!]); put(157, Array(link.utf8))
        put(257, Array("ustar".utf8) + [0]); put(263, Array("00".utf8))
        put(148, [UInt8](repeating: 0x20, count: 8))
        put(148, octal(h.reduce(0) { $0 + Int($1) }, 7) + [0x20])
        return h
    }

    static func padded(_ data: [UInt8]) -> [UInt8] { data + [UInt8](repeating: 0, count: (512 - data.count % 512) % 512) }

    /// A pax extended header ('x') holding one record.
    static func paxHeader(_ key: String, _ value: String) -> [UInt8] {
        let base = key.utf8.count + value.utf8.count + 3
        var n = base + 1
        while String(n).count + base != n { n = String(n).count + base }
        let body = Array("\(n) \(key)=\(value)\n".utf8)
        return ustarHeader("PaxHeader/x", size: body.count, type: "x") + padded(body)
    }

    @Test(arguments: [false, true])
    func ustarHardlinkSizeIsNotData(pax: Bool) async throws {
        // A hard link with a size and a body after it, then the end: ustar keeps that size although ustar links
        // carry no data; pax obeys it.
        let body = Self.pattern(512, seed: 5)
        var t = Self.ustarHeader("f", size: 3, type: "0") + Self.padded([1, 2, 3])
        if pax { t += Self.paxHeader("comment", "x") }
        t += Self.ustarHeader("h", size: 512, type: "1", link: "f") + body + [UInt8](repeating: 0, count: 1024)
        let url = Fixtures.tempDir().appendingPathComponent("h.tar")
        try Data(t).write(to: url)
        let dest = Self.outDir().appendingPathComponent("h")
        if pax {
            try await Self.extract(url, "h", to: dest)
            #expect(try [UInt8](Data(contentsOf: dest)) == body)
        } else {
            await #expect(throws: ArchiveError.entryNotFound("h")) { try await Self.extract(url, "h", to: dest) }
        }
    }

    @Test func newcEarlierEmptyLinkIsNotFound() async throws {
        let url = Fixtures.tempDir().appendingPathComponent("l.cpio")
        withUTF8CType {
            let a = archive_write_new()
            defer { archive_write_free(a) }
            #expect(archive_write_set_format_cpio_newc(a) == ARCHIVE_OK)
            #expect(archive_write_open_filename(a, url.path) == ARCHIVE_OK)
            for (path, data) in [("first", [UInt8]()), ("last", Self.pattern(100))] {
                let e = archive_entry_new()
                defer { archive_entry_free(e) }
                archive_entry_copy_pathname(e, path)
                archive_entry_set_filetype(e, UInt32(S_IFREG))
                archive_entry_set_perm(e, 0o644)
                archive_entry_set_dev(e, 1)
                archive_entry_set_ino64(e, 42)
                archive_entry_set_nlink(e, 2)
                archive_entry_set_size(e, Int64(data.count))
                #expect(archive_write_header(a, e) == ARCHIVE_OK)
                if !data.isEmpty {
                    #expect(data.withUnsafeBytes { archive_write_data(a, $0.baseAddress, $0.count) } == data.count)
                }
            }
            #expect(archive_write_close(a) == ARCHIVE_OK)
        }
        let dest = Self.outDir().appendingPathComponent("first")
        await #expect(throws: ArchiveError.entryNotFound("first")) { try await Self.extract(url, "first", to: dest) }
    }

    @Test func nonSparseEntryIsAsLongAsItsData() async throws {
        // A stored RAR 4 entry declaring 100 bytes but holding 10: libarchive ends it after the 10.
        let data = Self.pattern(10)
        let url = Fixtures.tempDir().appendingPathComponent("short.rar")
        try Data(SyntheticRAR4.bytes([(name: Array("f.bin".utf8), unicode: nil, data: data)], unpackedSizes: [0: 100]))
            .write(to: url)
        let dest = Self.outDir().appendingPathComponent("f.bin")
        try await Self.extract(url, "f.bin", to: dest)
        #expect(try [UInt8](Data(contentsOf: dest)) == data)
    }

    @Test func paxBodyInACompressedTarCountsAgainstTheDecodeCheck() async throws {
        // A 4 MiB pax comment ahead of the target, gzipped: a 512 KiB cap allows 2 MiB of decoding in all.
        var t = Self.paxHeader("comment", String(repeating: "a", count: 4 << 20))
        t += Self.ustarHeader("small.txt", size: 10, type: "0") + Self.padded(Self.pattern(10))
        t += [UInt8](repeating: 0, count: 1024)
        let url = Self.archive([Item(path: "ignored", data: t)], kind: "gz", name: "p.tar.gz")
        let dest = Self.outDir().appendingPathComponent("small.txt")
        await #expect(throws: ArchiveNestingError(limit: .extractedBytes)) {
            try await Self.extract(url, "small.txt", to: dest, maxBytes: 512 << 10)
        }
        #expect(Self.contents(dest.deletingLastPathComponent()).isEmpty)
        try await Self.extract(url, "small.txt", to: dest, maxBytes: 2 << 20)
        #expect(try [UInt8](Data(contentsOf: dest)) == Self.pattern(10))
    }
}

private extension String {
    func leftPadding(_ width: Int) -> String { String(repeating: "0", count: max(0, width - count)) + self }
}
