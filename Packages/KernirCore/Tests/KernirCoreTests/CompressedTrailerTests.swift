import Foundation
import Testing
@testable import KernirCore

/// A compressed archive's stream check (gzip CRC32 and ISIZE, the bzip2 stream CRC, the xz stream footer) sits
/// after the archive's own end marker. The format must read on to the end of the stream so the filter checks it,
/// or a damaged stream lists, extracts and repacks without an error. Tar's case (Kernir patch 0006) is covered by
/// DamagedChecksumTests.compressedTarBadEndIsCorrupted and its neighbours; cpio's (patch 0028) is here.
@Suite("Compressed stream trailers", .timeLimit(.minutes(5)))
struct CompressedTrailerTests {
    typealias D = DamagedChecksumTests

    /// A newc cpio of a small member then `last`: "small" (decoded whole while libarchive picks the format) or
    /// "large" (300 KB incompressible, so the stream ends more than a filter read past `TRAILER!!!`).
    static func compressedCpio(_ kind: String, shape: String) throws -> (bytes: [UInt8], files: [String: Data]) {
        let files = ["a.txt": D.small, "b.bin": shape == "large" ? D.large : D.small]
        let cpio = try Fixtures.archive("t.cpio", bsdtarArgs: ["--format", "newc", "--no-mac-metadata"], files: files)
        return (try D.compress(kind, try Data(contentsOf: cpio)), files)
    }

    @Test(arguments: ["gz", "bz2", "xz"], ["small", "large"])
    func compressedCpioIntactStillReads(kind: String, shape: String) async throws {
        let (c, files) = try Self.compressedCpio(kind, shape: shape)
        try await D.expectIntact(D.write(c, "t.cpio.\(kind)"), files: files, repackAs: .zip)
    }

    /// Upstream cpio returns EOF at `TRAILER!!!` without another read; the gzip filter hands out the output of the
    /// read that met its trailer and fails only the next one, so with a large last member a bad CRC32 or ISIZE
    /// listed, extracted and repacked silently. Patch 0028 reads the rest of the stream there, so open fails.
    @Test(arguments: [("gz", 8), ("gz", 4), ("bz2", 3), ("xz", 10)], ["small", "large"])
    func compressedCpioBadEndIsCorrupted(damage: (kind: String, fromEnd: Int), shape: String) async throws {
        let (c, _) = try Self.compressedCpio(damage.kind, shape: shape)
        let url = D.write(D.flip(c, at: c.count - damage.fromEnd), "t.cpio.\(damage.kind)")
        let open = await D.error { _ = try await Archive.open(at: url) }
        #expect(D.isCorrupted(open), "open: \(String(describing: open))")
    }

    /// A gzip stream cut right after the cpio (no trailer) is damaged too.
    @Test func cpioGzWithoutTrailerIsCorrupted() async throws {
        let (c, _) = try Self.compressedCpio("gz", shape: "large")
        let url = D.write(Array(c.dropLast(8)), "t.cpio.gz")
        let open = await D.error { _ = try await Archive.open(at: url) }
        #expect(D.isCorrupted(open), "open: \(String(describing: open))")
    }

    /// Bytes after `TRAILER!!!` are read past, not parsed: a cpio with junk there still opens and extracts,
    /// plain or inside an intact gzip stream.
    @Test(arguments: [false, true])
    func junkAfterCpioTrailerStillReads(gzipped: Bool) async throws {
        let files = ["a.txt": D.small, "b.bin": D.large]
        let cpio = try Fixtures.archive("t.cpio", bsdtarArgs: ["--format", "newc", "--no-mac-metadata"], files: files)
        let junked = try Data(contentsOf: cpio) + Data("junk after the end of the archive".utf8)
            + Data(repeating: 0x41, count: 200_000)
        let bytes = gzipped ? try D.gzip(junked) : [UInt8](junked)
        try await D.expectIntact(D.write(bytes, gzipped ? "j.cpio.gz" : "j.cpio"), files: files, repackAs: .zip)
    }

    /// Junk after the end of the compressed stream itself, past the filter's trailer. Patch 0028 drains the
    /// filter to its end, so each filter's own rule decides: xz decodes concatenated streams (LZMA_CONCATENATED)
    /// and fails on bytes that are neither stream padding nor a stream header, so the .cpio.xz no longer opens;
    /// gzip takes a next member only behind a gzip header and stops at anything else, so the .cpio.gz still reads.
    @Test(arguments: ["gz", "xz"])
    func junkAfterCompressedStream(kind: String) async throws {
        let (c, files) = try Self.compressedCpio(kind, shape: "large")
        let junked = c + Array("junk after the end of the compressed stream".utf8)
            + [UInt8](repeating: 0x41, count: 4096)
        let url = D.write(junked, "j.cpio.\(kind)")
        if kind == "xz" {
            let open = await D.error { _ = try await Archive.open(at: url) }
            #expect(D.isCorrupted(open), "open: \(String(describing: open))")
        } else {
            try await D.expectIntact(url, files: files, repackAs: .zip)
        }
    }

    // MARK: - Other formats read through a filter

    /// iso9660, zip (the streaming reader: a filter cannot seek), lha and rar (stored, SyntheticRAR4), each of a
    /// small member then a large one, gzip-compressed. Upstream each stopped at its end of archive (the last entry,
    /// the central directory, the 0 end byte, the end-of-archive block) like cpio, so a bad gzip trailer opened and
    /// extracted silently; patch 0028 drains them too.
    /// (A 7z inside gzip does not open at all: its reader must seek.)
    static func gzipped(_ ext: String) throws -> [UInt8] {
        let bytes: [UInt8]
        if ext == "lzh" {
            bytes = D.lha([("a.txt", D.small), ("b.bin", D.large)])
        } else if ext == "rar" {
            bytes = SyntheticRAR4.bytes([(Array("a.txt".utf8), nil, [UInt8](D.small)),
                                         (Array("b.bin".utf8), nil, [UInt8](D.large))])
        } else {
            let fmt = ext == "iso" ? "iso9660" : ext
            let u = try Fixtures.archive("t.\(ext)", bsdtarArgs: ["--format", fmt, "--no-mac-metadata"],
                                         files: ["a.txt": D.small, "b.bin": D.large])
            bytes = [UInt8](try Data(contentsOf: u))
        }
        return try D.gzip(Data(bytes))
    }

    @Test(arguments: ["iso", "zip", "lzh", "rar"])
    func gzippedArchiveIntactStillReads(ext: String) async throws {
        try await D.expectIntact(D.write(try Self.gzipped(ext), "t.\(ext).gz"),
                                 files: ["a.txt": D.small, "b.bin": D.large], repackAs: .zip)
    }

    @Test(arguments: ["iso", "zip", "lzh", "rar"], [8, 4])
    func gzippedArchiveBadTrailerIsCorrupted(ext: String, fromEnd: Int) async throws {
        let g = try Self.gzipped(ext)
        let url = D.write(D.flip(g, at: g.count - fromEnd), "t.\(ext).gz")
        let open = await D.error { _ = try await Archive.open(at: url) }
        #expect(D.isCorrupted(open), "open: \(String(describing: open))")
    }
}
