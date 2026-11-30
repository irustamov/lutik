import Foundation
import Testing
@testable import KernirCore

/// `ArchiveReading.test` over concatenated xz streams and zstd frames: every stream's check and every frame's
/// content checksum is verified, and the coverage reflects all of them, not only the first.
struct IntegrityTestStreamTests {
    static func fixture(_ rel: String) -> URL { ReaderListingTests.fixture(rel) }
    static func bytes(_ rel: String) throws -> [UInt8] { [UInt8](try Data(contentsOf: fixture(rel))) }

    /// The stored check of the last block of the xz stream `b` (a whole stream, no padding): the check field
    /// right before the index, whose size the footer's backward size gives.
    static func lastXzCheck(_ b: [UInt8]) -> Range<Int> {
        let size = [0: 0, 1: 4, 4: 8, 10: 32][Int(b[7] & 0x0F)] ?? 0
        let backward = (0..<4).reduce(0) { $0 | Int(b[b.count - 8 + $1]) << (8 * $1) }
        let indexStart = b.count - 12 - (backward + 1) * 4
        return (indexStart - size)..<indexStart
    }

    /// An xz stream with check type None (the Compression framework writes no check).
    static func uncheckedXz() throws -> [UInt8] {
        let text = Data(String(repeating: "no check here\n", count: 500).utf8)
        let xz = [UInt8](try (text as NSData).compressed(using: .lzma) as Data)
        #expect(xz[7] & 0x0F == 0, "the Compression framework now writes a check")
        return xz
    }

    /// single/notes.txt.zst without its content checksum.
    static func uncheckedZst() throws -> [UInt8] {
        var zst = try bytes("single/notes.txt.zst")
        zst[4] &= ~0x04
        zst.removeLast(4)
        return zst
    }

    /// Two copies of `rel` back to back; in the bad one only the second stream's check (xz) or the second
    /// frame's content checksum (zstd) is flipped. The listing comes from the clean pair, the pass reads the
    /// bad one (the session seam: small damaged files already fail at open).
    @Test(arguments: [("single/notes.txt.xz", ArchiveFormat.xz), ("tar/basic.tar.xz", .tarXz),
                      ("single/notes.txt.zst", .zstd), ("tar/basic.tar.zst", .tarZstd)])
    func damageInTheSecondStreamFailsTheTest(_ rel: String, _ format: ArchiveFormat) async throws {
        let one = try Self.bytes(rel)
        let ext = rel.hasSuffix(".xz") ? "xz" : "zst"
        let good = DamagedEncryptedZipTests.write(one + one, "two.\(format).\(ext)")
        var damaged = one + one
        if ext == "xz" {
            let check = Self.lastXzCheck(one)
            #expect(!check.isEmpty)
            damaged[one.count + check.lowerBound] ^= 0x01
        } else {
            #expect(one[4] & 0x04 != 0, "the fixture's frame has no content checksum")
            damaged[damaged.count - 1] ^= 0x01
        }
        let bad = DamagedEncryptedZipTests.write(damaged, "two-bad.\(format).\(ext)")

        let r = try await LibArchiveReader.open(at: good, password: nil)
        #expect(r.format == format)
        let clean = try await r.test(progress: nil)
        #expect(clean.isClean && clean.coverage == .dataChecksums, "\(IntegrityTestTests.describe(clean))")

        let report = try r.integrityTest(progress: nil) { () throws(ArchiveError) -> ReadSession in
            try ReadSession(url: bad, password: nil)
        }
        print("ITEST \(rel) x2, second check flipped (session seam): \(IntegrityTestTests.describe(report))")
        IntegrityTestTests.expectWholeStreamFailure(report, r)
        #expect(report.coverage == .dataChecksums)
    }

    /// A later xz stream with check type None makes the file `.headersOnly`, wherever it sits; stream padding
    /// between streams is skipped.
    @Test func uncheckedLaterXzStreamIsHeadersOnly() throws {
        let checked = try Self.bytes("single/notes.txt.xz")
        let none = try Self.uncheckedXz()
        let pad = [UInt8](repeating: 0, count: 8)
        for (parts, expected) in [([checked, checked], ArchiveIntegrityCoverage.dataChecksums),
                                  ([checked, pad, checked, pad], .dataChecksums),
                                  ([checked, none], .headersOnly), ([none, checked], .headersOnly),
                                  ([checked, pad, none, checked], .headersOnly)] {
            let url = DamagedEncryptedZipTests.write(parts.flatMap { $0 }, "mixed.xz")
            for format in [ArchiveFormat.xz, .tarXz] {
                #expect(LibArchiveReader.integrityCoverage(for: format, urls: [url]) == expected,
                        "\(parts.map(\.count)) as \(format)")
            }
        }
    }

    /// A file the walk cannot follow (trailing bytes, a truncated part) keeps the first stream or frame's answer.
    @Test func unwalkableFilesFallBackToTheFirstPart() throws {
        let xz = try Self.bytes("single/notes.txt.xz")
        let zst = try Self.bytes("single/notes.txt.zst")
        let none = try Self.uncheckedXz()
        let truncatedXz: [UInt8] = none + Array(xz.dropLast(4))
        let truncatedZst: [UInt8] = zst + Array(zst.dropLast(1))
        let cases: [([UInt8], ArchiveFormat, ArchiveIntegrityCoverage)] = [
            (xz + [1, 2, 3, 4], .xz, .dataChecksums), (truncatedXz, .xz, .headersOnly),
            ([0, 0, 0, 0] + xz, .xz, .dataChecksums), (zst + [0xFF], .zstd, .dataChecksums),
            (truncatedZst, .zstd, .dataChecksums),
        ]
        for (b, format, expected) in cases {
            let url = DamagedEncryptedZipTests.write(b, "odd")
            let walked = format == .xz ? LibArchiveReader.xzStreamsAllChecked(at: url)
                : LibArchiveReader.zstdFramesAllChecked(at: url)
            #expect(walked == nil, "\(b.count) bytes as \(format)")
            #expect(LibArchiveReader.integrityCoverage(for: format, urls: [url]) == expected, "\(b.count) as \(format)")
        }
        #expect(LibArchiveReader.xzStreamsAllChecked(at: Self.fixture("single/notes.txt.zst")) == nil)
        #expect(LibArchiveReader.zstdFramesAllChecked(at: Self.fixture("single/notes.txt.xz")) == nil)
    }

    /// A later zstd frame without a content checksum makes the file `.headersOnly`; skippable frames anywhere
    /// are skipped.
    @Test func uncheckedLaterZstdFrameIsHeadersOnly() throws {
        let checked = try Self.bytes("single/notes.txt.zst")
        let none = try Self.uncheckedZst()
        let skippable: [UInt8] = [0x5A, 0x2A, 0x4D, 0x18, 3, 0, 0, 0, 1, 2, 3]
        let bigTar = try Self.bytes("tar/basic.tar.zst")
        for (parts, expected) in [([checked, checked], ArchiveIntegrityCoverage.dataChecksums),
                                  ([skippable, checked, skippable, checked], .dataChecksums),
                                  ([bigTar, bigTar], .dataChecksums),
                                  ([checked, none], .headersOnly), ([none, checked], .headersOnly),
                                  ([bigTar, skippable, none], .headersOnly)] {
            let url = DamagedEncryptedZipTests.write(parts.flatMap { $0 }, "mixed.zst")
            for format in [ArchiveFormat.zstd, .tarZstd] {
                #expect(LibArchiveReader.integrityCoverage(for: format, urls: [url]) == expected,
                        "\(parts.map(\.count)) as \(format)")
            }
        }
    }

    /// The offset of the first block header in the zstd frame `b` (no skippable frame first).
    static func firstZstdBlock(_ b: [UInt8]) -> Int {
        let d = b[4]
        let singleSegment = d & 0x20 != 0
        return 5 + (singleSegment ? 0 : 1) + [0, 1, 2, 4][Int(d & 0x03)] + [singleSegment ? 1 : 0, 2, 4, 8][Int(d >> 6)]
    }

    /// A hand-made zstd frame with a content checksum and `blocks` empty raw blocks (only the walk reads it).
    static func emptyBlocksZst(_ blocks: Int) -> [UInt8] {
        var b: [UInt8] = [0x28, 0xB5, 0x2F, 0xFD, 0x24, 0x00]   // single segment, 1-byte content size 0, checksum
        b.reserveCapacity(6 + 3 * blocks + 4)
        for k in 0..<blocks { b += [k == blocks - 1 ? 1 : 0, 0, 0] }
        return b + [0, 0, 0, 0]
    }

    /// Damaged lengths and reserved values make the walk give up (nil), and the coverage is the first part's.
    @Test func damagedFieldsStopTheWalk() throws {
        let xz = try Self.bytes("single/notes.txt.xz")
        let zst = try Self.bytes("single/notes.txt.zst")
        var hugeBackward = xz
        for k in 1...4 { hugeBackward[xz.count - 4 - k] = 0xFF }   // backward size 0xFFFFFFFF
        var manyRecords = xz
        let backward = (0..<4).reduce(0) { $0 | Int(xz[xz.count - 8 + $1]) << (8 * $1) }
        let indexSize = (backward + 1) * 4
        let indexStart = xz.count - 12 - indexSize
        #expect(xz[indexStart] == 0 && xz[indexStart + 1] < 0x80 && indexSize < 0x7F)
        manyRecords[indexStart + 1] = UInt8(indexSize + 1)   // more records than the index has bytes
        let block = Self.firstZstdBlock(zst)
        #expect((zst[block] >> 1) & 0x03 != 1, "the fixture's first block is RLE")
        var pastEOF = zst
        pastEOF[block] |= 0xF8
        pastEOF[block + 1] = 0xFF
        pastEOF[block + 2] = 0xFF
        var reserved = zst
        reserved[block] |= 0x06
        let hugeSkippable: [UInt8] = [0x50, 0x2A, 0x4D, 0x18, 0xFF, 0xFF, 0xFF, 0xFF] + zst
        let cases: [(String, [UInt8], ArchiveFormat)] = [
            ("xz backward size 0xFFFFFFFF", hugeBackward, .xz), ("xz record count > index", manyRecords, .xz),
            ("zstd skippable 0xFFFFFFFF", hugeSkippable, .zstd), ("zstd block past EOF", pastEOF, .zstd),
            ("zstd block type 3", reserved, .zstd),
        ]
        for (name, b, format) in cases {
            let url = DamagedEncryptedZipTests.write(b, "damaged-field")
            let walked = format == .xz ? LibArchiveReader.xzStreamsAllChecked(at: url)
                : LibArchiveReader.zstdFramesAllChecked(at: url)
            #expect(walked == nil, "\(name)")
            #expect(LibArchiveReader.integrityCoverage(for: format, urls: [url]) == .dataChecksums, "\(name)")
        }
    }

    /// Stream padding is skipped up to 1 MiB; past that the walk gives up.
    @Test func xzStreamPaddingIsCapped() throws {
        let xz = try Self.bytes("single/notes.txt.xz")
        let cap = 1 << 20
        let atCap = DamagedEncryptedZipTests.write(xz + [UInt8](repeating: 0, count: cap) + xz, "pad-cap.xz")
        #expect(LibArchiveReader.xzStreamsAllChecked(at: atCap) == true)
        let trailing = DamagedEncryptedZipTests.write(xz + [UInt8](repeating: 0, count: cap), "pad-end.xz")
        #expect(LibArchiveReader.xzStreamsAllChecked(at: trailing) == true)
        let over = DamagedEncryptedZipTests.write(xz + [UInt8](repeating: 0, count: cap + 4), "pad-over.xz")
        #expect(LibArchiveReader.xzStreamsAllChecked(at: over) == nil)
        #expect(LibArchiveReader.integrityCoverage(for: .xz, urls: [over]) == .dataChecksums)
    }

    /// A file of skippable frames only holds no zstd frame: the walk cannot tell.
    @Test func onlySkippableZstdFramesIsUnknown() throws {
        let skippable: [UInt8] = [0x5A, 0x2A, 0x4D, 0x18, 3, 0, 0, 0, 1, 2, 3]
        let url = DamagedEncryptedZipTests.write(skippable + skippable, "skippable-only.zst")
        #expect(LibArchiveReader.zstdFramesAllChecked(at: url) == nil)
        #expect(LibArchiveReader.integrityCoverage(for: .zstd, urls: [url]) == .dataChecksums)
    }

    /// The zstd walk stops past `streamScanMaxBlocks` blocks.
    @Test func zstdBlockCap() {
        let cap = LibArchiveReader.streamScanMaxBlocks
        #expect(cap <= 65_536)
        let at = DamagedEncryptedZipTests.write(Self.emptyBlocksZst(cap), "blocks-cap.zst")
        #expect(LibArchiveReader.zstdFramesAllChecked(at: at) == true)
        let over = DamagedEncryptedZipTests.write(Self.emptyBlocksZst(cap + 1), "blocks-over.zst")
        #expect(LibArchiveReader.zstdFramesAllChecked(at: over) == nil)
    }

    /// A cancelled task stops the walks within 1024 blocks, frames or streams (nil: the first part decides).
    @Test func cancelledWalkIsUnknown() async throws {
        let xz = try Self.bytes("single/notes.txt.xz")
        let manyBlocks = DamagedEncryptedZipTests.write(Self.emptyBlocksZst(2_100), "many-blocks.zst")
        let manyFrames = DamagedEncryptedZipTests.write(Array(Array(repeating: Self.emptyBlocksZst(1), count: 2_100)
            .joined()), "many-frames.zst")
        let manyStreams = DamagedEncryptedZipTests.write(Array(Array(repeating: xz, count: 2_100).joined()),
                                                         "many-streams.xz")
        func walk(cancelled: Bool) async -> [Bool?] {
            await Task {
                if cancelled { withUnsafeCurrentTask { $0?.cancel() } }
                return [LibArchiveReader.zstdFramesAllChecked(at: manyBlocks),
                        LibArchiveReader.zstdFramesAllChecked(at: manyFrames),
                        LibArchiveReader.xzStreamsAllChecked(at: manyStreams)]
            }.value
        }
        #expect(await walk(cancelled: false) == [true, true, true])
        #expect(await walk(cancelled: true) == [nil, nil, nil])
    }
}
