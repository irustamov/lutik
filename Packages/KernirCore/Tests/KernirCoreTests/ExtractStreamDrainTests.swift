import Foundation
import Testing
@testable import KernirCore

/// A compressed tar's stream check (gzip CRC32/ISIZE, bzip2 stream CRC, xz footer) sits after the last header.
/// The listing walk reads to the end (patch 0006), so a damaged end fails open; extraction re-reads the file and
/// used to stop at the last wanted entry, so a selection that ends early never reached the check. These archives
/// are damaged in place after open with the file's stamp kept (same inode, size and mtime), which `makeSession`
/// cannot tell from the file it listed: extracting only the first entry must still fail `.corrupted`. Only
/// `extract` reads on to the end; `extractToTemporaryFile` (previews, opens, nested drill-in) stops at its entry.
struct ExtractStreamDrainTests {
    typealias D = DamagedChecksumTests

    /// Flips the byte `fromEnd` bytes before the end of `url` in place, keeping its inode, size, atime and mtime.
    static func damageInPlace(_ url: URL, fromEnd: Int) throws {
        let fd = Darwin.open(url.path, O_RDWR)
        try #require(fd >= 0, "open: \(String(cString: strerror(errno)))")
        defer { close(fd) }
        var st = stat()
        try #require(fstat(fd, &st) == 0)
        let offset = off_t(st.st_size) - off_t(fromEnd)
        var byte: UInt8 = 0
        try #require(pread(fd, &byte, 1, offset) == 1)
        byte ^= 0x5A
        try #require(pwrite(fd, &byte, 1, offset) == 1)
        var times = [st.st_atimespec, st.st_mtimespec]
        try #require(futimens(fd, &times) == 0, "futimens: \(String(cString: strerror(errno)))")
    }

    /// a.txt (small) then b.bin (300 KB incompressible), so the stream's end lies well past what the first
    /// entry and libarchive's format bidding read.
    static func openLarge(_ kind: String) async throws -> (reader: LibArchiveReader, url: URL, files: [String: Data]) {
        try await open(kind, shape: "large")
    }

    static func open(_ kind: String, shape: String) async throws
        -> (reader: LibArchiveReader, url: URL, files: [String: Data]) {
        let (t, files) = try D.compressedTar(kind, shape: shape)
        let url = D.write(t, "t.\(D.tarKinds[kind]!.ext)")
        return (try await LibArchiveReader.open(at: url, password: nil), url, files)
    }

    @Test(arguments: [("gz", 8), ("gz", 4), ("bz2", 3), ("xz", 10)])
    func damagedEndFailsExtractOfFirstEntryOnly(damage: (kind: String, fromEnd: Int)) async throws {
        let (reader, url, _) = try await Self.openLarge(damage.kind)
        let before = try FileStamp(url: url)
        try Self.damageInPlace(url, fromEnd: damage.fromEnd)
        try #require(try FileStamp(url: url) == before, "the in-place damage changed the file's stamp")

        let dest = Fixtures.tempDir()
        let error = await D.error { try await reader.extract(["a.txt"], to: dest, progress: nil) }
        #expect(D.isCorrupted(error), "extract: \(String(describing: error))")

    }

    /// Extracting everything fails too. In the "padded" shape about 1 MiB of tar record padding follows the
    /// end blocks, more than a filter read of output, so the last entry's data never reaches the stream's
    /// check: the main loop finishes (both files are in place) and the drain after it throws. In the "large"
    /// shape the check may come within the filter read that ends b.bin, so only the error is asserted.
    @Test(arguments: [("gz", 8), ("gz", 4), ("bz2", 3), ("xz", 10)], ["padded", "large"])
    func damagedEndFailsExtractOfEverything(damage: (kind: String, fromEnd: Int), shape: String) async throws {
        let (reader, url, files) = try await Self.open(damage.kind, shape: shape)
        let before = try FileStamp(url: url)
        try Self.damageInPlace(url, fromEnd: damage.fromEnd)
        try #require(try FileStamp(url: url) == before, "the in-place damage changed the file's stamp")

        let dest = Fixtures.tempDir()
        let error = await D.error { try await reader.extract(nil, to: dest, progress: nil) }
        #expect(D.isCorrupted(error), "extract: \(String(describing: error))")
        if shape == "padded" {
            for (name, data) in files {
                #expect(FileManager.default.contents(atPath: dest.appendingPathComponent(name).path) == data,
                        "\(name) not in place: the main loop failed, not the drain")
            }
        }
    }

    /// A preview reads only up to its entry: `extractToTemporaryFile` never drains the stream (open already
    /// read it to its end), so a damaged end it never reaches does not fail it.
    @Test(arguments: [("gz", 8), ("gz", 4), ("bz2", 3), ("xz", 10)])
    func damagedEndStillPreviewsFirstEntry(damage: (kind: String, fromEnd: Int)) async throws {
        let (reader, url, files) = try await Self.openLarge(damage.kind)
        let before = try FileStamp(url: url)
        try Self.damageInPlace(url, fromEnd: damage.fromEnd)
        try #require(try FileStamp(url: url) == before, "the in-place damage changed the file's stamp")

        let temp = try await reader.extractToTemporaryFile("a.txt")
        #expect(FileManager.default.contents(atPath: temp.path) == files["a.txt"])
    }

    /// Cancelling once the only wanted entry is in place stops the drain. a.txt is empty, so the progress is
    /// counted in entries and its single report below 1 comes after a.txt is moved into place, when the main
    /// loop has nothing left: the drain's own check is the one that throws. b.bin (300 KB) is drained, not
    /// written.
    @Test(arguments: ["gz", "bz2", "xz"])
    func cancelAfterLastWantedEntryStopsDrain(kind: String) async throws {
        let tar = try Fixtures.archive("t.tar", bsdtarArgs: ["--no-mac-metadata"], files: ["a.txt": Data(), "b.bin": D.large])
        let url = D.write(try D.compress(kind, try Data(contentsOf: tar)), "t.\(D.tarKinds[kind]!.ext)")
        let reader = try await LibArchiveReader.open(at: url, password: nil)
        let dest = Fixtures.tempDir()
        let task = Task {
            try await reader.extract(["a.txt"], to: dest, progress: { fraction, _ in
                if fraction > 0, fraction < 1 { withUnsafeCurrentTask { $0?.cancel() } }
            })
        }
        let result = await task.result
        #expect(throws: ArchiveError.cancelled) { try result.get() }
        #expect(FileManager.default.fileExists(atPath: dest.appendingPathComponent("a.txt").path),
                "a.txt not in place: the main loop was cancelled, not the drain")
        #expect(!FileManager.default.fileExists(atPath: dest.appendingPathComponent("b.bin").path))
    }

    @Test(arguments: ["gz", "bz2", "xz"])
    func intactEndExtractsFirstEntryOnly(kind: String) async throws {
        let (reader, _, files) = try await Self.openLarge(kind)
        let dest = Fixtures.tempDir()
        try await reader.extract(["a.txt"], to: dest, progress: nil)
        #expect(FileManager.default.contents(atPath: dest.appendingPathComponent("a.txt").path) == files["a.txt"])
        #expect(!FileManager.default.fileExists(atPath: dest.appendingPathComponent("b.bin").path))

        let temp = try await reader.extractToTemporaryFile("a.txt")
        #expect(FileManager.default.contents(atPath: temp.path) == files["a.txt"])
    }
}
