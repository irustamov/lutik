import CLibArchive
import Foundation
import Testing
@testable import KernirCore

/// Kernir patch 0029: sizes a crafted header declares are refused, not drained or held.
/// - tar: a pax extended header over 1 GiB and a GNU long name/link (L/K) or Solaris ACL (A) over 1 MiB fail the header
///   (ARCHIVE_FATAL); upstream read and discarded the whole declared body (up to 2^60 bytes) first, through any
///   filter, then went on with a warning.
/// - 7z: a symlink whose target is over 1 MiB fails (upstream 3.8.10 already refuses it; covered here).
/// - streaming zip: a symlink with a data descriptor (bit 3, sizes 0 in the local header) reads its target
///   through the entry's data path; upstream gave it an empty target (stored) or a first decoded chunk (deflate).
@Suite("Reader size caps (patch 0029)", .timeLimit(.minutes(3)))
struct ReaderSizeCapTests {
    typealias D = DamagedChecksumTests
    typealias E = ExtractEntryForPreviewTests

    /// Serves `head`, then `fill` bytes in 64 KiB blocks up to `cap` bytes in all, counting what it served.
    final class FillSource {
        let head: UnsafeMutableRawBufferPointer
        let block = UnsafeMutableRawBufferPointer.allocate(byteCount: 64 * 1024, alignment: 1)
        let cap: Int
        var served = 0

        init(_ head: [UInt8], fill: UInt8, cap: Int) {
            self.head = .allocate(byteCount: head.count, alignment: 1)
            self.head.copyBytes(from: head)
            block.initializeMemory(as: UInt8.self, repeating: fill)
            self.cap = cap
        }

        deinit { head.deallocate(); block.deallocate() }

        func next(_ buf: UnsafeMutablePointer<UnsafeRawPointer?>) -> Int {
            if served < head.count {
                buf.pointee = UnsafeRawPointer(head.baseAddress! + served)
                let n = head.count - served
                served += n
                return n
            }
            guard served < cap else { return 0 }
            buf.pointee = UnsafeRawPointer(block.baseAddress!)
            served += block.count
            return block.count
        }
    }

    /// Reads tar headers from `head` followed by an endless run of "A" (capped at 3 GiB), up to 8 headers.
    /// Returns the last status, the bytes the reader pulled, and the error message.
    static func tarWalk(_ head: [UInt8]) throws -> (status: Int32, served: Int, error: String) {
        let source = FillSource(head, fill: 0x41, cap: 3 << 30)
        let a = try #require(archive_read_new())
        defer { archive_read_free(a) }
        archive_read_support_format_tar(a)
        let ctx = Unmanaged.passUnretained(source).toOpaque()
        let r = archive_read_open(a, ctx, nil, { _, ctx, buf in
            Unmanaged<FillSource>.fromOpaque(ctx!).takeUnretainedValue().next(buf!)
        }, nil)
        try #require(r == ARCHIVE_OK)
        var entry: OpaquePointer?
        var status = archive_read_next_header(a, &entry)
        var headers = 1
        while (status == ARCHIVE_OK || status == ARCHIVE_WARN) && headers < 8 {
            status = archive_read_next_header(a, &entry)
            headers += 1
        }
        let message = archive_error_string(a).map { String(cString: $0) } ?? ""
        return (status, source.served, message)
    }

    /// The special headers with a hostile size, each just above its bound: a pax 'x' and 'g' header of
    /// 1 GiB + 512 and GNU 'L' and 'K' and Solaris ACL 'A' headers of 1 MiB + 512.
    static let hostile: [(type: Character, size: Int)] = [
        ("x", (1 << 30) + 512), ("g", (1 << 30) + 512), ("L", (1 << 20) + 512), ("K", (1 << 20) + 512),
        ("A", (1 << 20) + 512),
    ]

    /// Upstream consumed the declared body (here a run of "A", as from a decompression bomb) before warning:
    /// over a GiB pulled through the reader for one 512-byte header. Now the header fails at once.
    @Test(arguments: [0, 1, 2, 3, 4])
    func hostileSpecialHeaderSizeFailsFast(_ i: Int) async throws {
        let (type, size) = Self.hostile[i]
        let dir = Fixtures.tempDir()
        let free = IntegrityTestTests.freeSpace(dir)
        try await IntegrityTestTests.withFreeSpaceWatchdog(dir, floor: free - (1 << 30), cleanup: [dir]) {
            let head = E.ustarHeader("././@LongLink", size: size, type: type)
            let started = ContinuousClock.now
            let walk = try Self.tarWalk(head)
            #expect(walk.status == ARCHIVE_FATAL, "\(type): status \(walk.status) \(walk.error)")
            #expect(walk.served < 1 << 20, "\(type): read \(walk.served) bytes for one header")
            #expect(walk.error.contains("too large"), "\(type): \(walk.error)")
            #expect(ContinuousClock.now - started < .seconds(5))
        }
    }

    /// Through the engine, gzip-compressed: open fails `.corrupted`.
    @Test(arguments: [0, 2])
    func hostileSpecialHeaderInGzipIsCorrupted(_ i: Int) async throws {
        let (type, size) = Self.hostile[i]
        let tar = E.ustarHeader("././@LongLink", size: size, type: type) + [UInt8](repeating: 0x41, count: 256 << 10)
        let url = D.write(try D.gzip(Data(tar)), "h.tar.gz")
        let open = await D.error { _ = try await Archive.open(at: url) }
        #expect(D.isCorrupted(open), "open: \(String(describing: open))")
    }

    /// Bodies under the bounds still read: a 2 MiB pax header (a long comment record) and GNU long name and
    /// long link headers.
    @Test func validLargePaxHeaderStillReads() async throws {
        let data = Array("pax payload\n".utf8)
        let tar = E.paxHeader("comment", String(repeating: "c", count: 2 << 20))
            + E.ustarHeader("a.txt", size: data.count, type: "0") + E.padded(data)
            + [UInt8](repeating: 0, count: 1024)
        try await D.expectIntact(D.write(tar, "p.tar"), files: ["a.txt": Data(data)], repackAs: .zip)
    }

    @Test func validGnuLongNameStillReads() async throws {
        let long = (0..<30).map { "folder\($0)" }.joined(separator: "/") + "/file.txt"
        let target = (0..<20).map { "t\($0)" }.joined(separator: "/") + "/target.txt"
        let data = Array("long name payload\n".utf8)
        let name = Array(long.utf8) + [0]
        let link = Array(target.utf8) + [0]
        let tar = E.ustarHeader("././@LongLink", size: name.count, type: "L") + E.padded(name)
            + E.ustarHeader(String(long.prefix(99)), size: data.count, type: "0") + E.padded(data)
            + E.ustarHeader("././@LongLink", size: link.count, type: "K") + E.padded(link)
            + E.ustarHeader("link", size: 0, type: "2", link: String(target.prefix(99)))
            + [UInt8](repeating: 0, count: 1024)
        let reader = try await LibArchiveReader.open(at: D.write(tar, "l.tar"), password: nil)
        #expect(reader.entries.map(\.path).contains(long))
        #expect(reader.symlinkTargetByPath["link"] == target)
        let out = try await reader.extractToTemporaryFile(long)
        #expect(FileManager.default.contents(atPath: out.path) == Data(data))
    }

    // MARK: - 7z symlink

    /// A store-only 7z (libarchive's writer) of a.txt and a symlink "link" -> `target`.
    static func sevenZipSymlink(_ target: String) throws -> URL {
        let url = Fixtures.tempDir().appendingPathComponent("s.7z")
        let w = try #require(archive_write_new())
        defer { archive_write_free(w) }
        try #require(archive_write_set_format_7zip(w) == ARCHIVE_OK)
        try #require(archive_write_set_format_option(w, "7zip", "compression", "store") == ARCHIVE_OK)
        try #require(archive_write_open_filename(w, url.path) == ARCHIVE_OK)
        let data = Array("seven zip payload\n".utf8)
        let file = try #require(archive_entry_new())
        defer { archive_entry_free(file) }
        archive_entry_set_pathname(file, "a.txt")
        archive_entry_set_filetype(file, UInt32(0o100000))
        archive_entry_set_perm(file, 0o644)
        archive_entry_set_size(file, la_int64_t(data.count))
        try #require(archive_write_header(w, file) == ARCHIVE_OK)
        #expect(archive_write_data(w, data, data.count) == data.count)
        let link = try #require(archive_entry_new())
        defer { archive_entry_free(link) }
        archive_entry_set_pathname(link, "link")
        archive_entry_set_filetype(link, UInt32(0o120000))
        archive_entry_set_perm(link, 0o777)
        archive_entry_set_symlink(link, target)
        try #require(archive_write_header(w, link) == ARCHIVE_OK)
        try #require(archive_write_close(w) == ARCHIVE_OK)
        return url
    }

    @Test func sevenZipOversizedSymlinkFails() async throws {
        let url = try Self.sevenZipSymlink(String(repeating: "a/", count: (1 << 19) + 1))
        let e = await D.error {
            let r = try await Archive.open(at: url)
            try await r.extract(nil, to: Fixtures.tempDir(), progress: nil)
        }
        #expect(D.isCorrupted(e), "\(String(describing: e))")
    }

    @Test func sevenZipSymlinkStillReads() async throws {
        let target = (0..<40).map { "d\($0)" }.joined(separator: "/") + "/a.txt"
        let reader = try await LibArchiveReader.open(at: try Self.sevenZipSymlink(target), password: nil)
        #expect(reader.symlinkTargetByPath["link"] == target)
    }

    // MARK: - Streaming zip symlink with a data descriptor

    /// No end record, so the streaming reader reads it: "link" (a Unix symlink by its 0x6c78 extra
    /// field) with bit 3 set and sizes 0, `body` (method `method`), its data descriptor, a stored
    /// small.txt, then a central directory signature, where the streaming reader stops (without it the
    /// input ends with no end marker: a truncated zip).
    static func streamingZip(linkBody body: [UInt8], method: Int, plain: [UInt8]) -> [UInt8] {
        let small = Array("small file\n".utf8)
        var z = E.streamingZipLocal("link", flags: 0x08, method: method, crc: 0, csize: 0, usize: 0,
                                    extra: E.symlinkExtra)
        z += body + E.le32(0x08074b50) + E.le32(SyntheticZip.crc32(plain)) + E.le32(UInt32(body.count))
            + E.le32(UInt32(plain.count))
        z += E.streamingZipLocal("small.txt", flags: 0, method: 0, crc: SyntheticZip.crc32(small),
                                 csize: small.count, usize: small.count)
        return z + small + E.le32(0x02014b50) + [UInt8](repeating: 0, count: 42)
    }

    /// Serves `bytes` in blocks of `block` bytes, counting what it served.
    final class BlockSource {
        let bytes: UnsafeMutableRawBufferPointer
        let block: Int
        var served = 0

        init(_ bytes: [UInt8], block: Int) {
            self.bytes = .allocate(byteCount: bytes.count, alignment: 1)
            self.bytes.copyBytes(from: bytes)
            self.block = block
        }

        deinit { bytes.deallocate() }

        func next(_ buf: UnsafeMutablePointer<UnsafeRawPointer?>) -> Int {
            let n = min(block, bytes.count - served)
            buf.pointee = UnsafeRawPointer(bytes.baseAddress! + served)
            served += n
            return n
        }
    }

    /// The first header of `zip` through the streaming zip reader alone, the input served in blocks of
    /// `block` bytes: status, error message, symlink target, file type and the bytes the reader pulled.
    static func zipFirstHeader(_ zip: [UInt8], block: Int = 1 << 20) throws
        -> (status: Int32, error: String, link: String?, type: UInt32, served: Int) {
        let source = BlockSource(zip, block: block)
        let a = try #require(archive_read_new())
        defer { archive_read_free(a) }
        archive_read_support_format_zip_streamable(a)
        let ctx = Unmanaged.passUnretained(source).toOpaque()
        let r = archive_read_open(a, ctx, nil, { _, ctx, buf in
            Unmanaged<BlockSource>.fromOpaque(ctx!).takeUnretainedValue().next(buf!)
        }, nil)
        try #require(r == ARCHIVE_OK)
        var entry: OpaquePointer?
        let status = archive_read_next_header(a, &entry)
        let message = archive_error_string(a).map { String(cString: $0) } ?? ""
        guard status >= ARCHIVE_WARN, let entry else { return (status, message, nil, 0, source.served) }
        return (status, message, archive_entry_symlink(entry).map { String(cString: $0) },
                UInt32(archive_entry_filetype(entry)), source.served)
    }

    /// A zstd frame (128 KiB window, no content size, no checksum) of RLE blocks: `count` zero bytes in
    /// 4 bytes per 8 KiB (3-byte block header: last flag, type 1 = RLE, regenerated size; then the byte).
    static func zstdZeros(_ count: Int) -> [UInt8] {
        var out: [UInt8] = [0x28, 0xB5, 0x2F, 0xFD, 0x00, 0x38]
        var left = count
        repeat {
            let n = min(8 * 1024, left)
            left -= n
            let h = UInt32(n) << 3 | 1 << 1 | (left == 0 ? 1 : 0)
            out += [UInt8(h & 0xff), UInt8(h >> 8 & 0xff), UInt8(h >> 16 & 0xff), 0]
        } while left > 0
        return out
    }

    @Test(arguments: [0, 8])
    func streamingZipSymlinkWithDataDescriptorReadsItsTarget(method: Int) async throws {
        let target = Array("small.txt".utf8)
        let body = method == 0 ? target : [UInt8](try (Data(target) as NSData).compressed(using: .zlib) as Data)
        let url = D.write(Self.streamingZip(linkBody: body, method: method, plain: target), "s.zip")
        let reader = try await LibArchiveReader.open(at: url, password: nil)
        #expect(reader.entries.map(\.path).sorted() == ["link", "small.txt"])
        #expect(reader.symlinkTargetByPath["link"] == "small.txt")
        let dest = Fixtures.tempDir()
        try await reader.extract(nil, to: dest, progress: nil)
        let link = dest.appendingPathComponent("link").path
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: link)) == "small.txt")
        #expect(FileManager.default.contents(atPath: dest.appendingPathComponent("small.txt").path)
                == Data("small file\n".utf8))
    }

    /// A data-descriptor symlink body is held in memory, so it has the 64 KiB bound of a sized one.
    @Test func streamingZipOversizedSymlinkBodyFails() async throws {
        let plain = [UInt8](repeating: 0x61, count: 100 << 10)
        let body = [UInt8](try (Data(plain) as NSData).compressed(using: .zlib) as Data)
        let zip = Self.streamingZip(linkBody: body, method: 8, plain: plain)
        let walk = try Self.zipFirstHeader(zip)
        #expect(walk.status == ARCHIVE_FATAL, "\(walk.status) \(walk.error)")
        #expect(walk.error.contains("oversized link entry"), "\(walk.error)")
        let e = await D.error { _ = try await Archive.open(at: D.write(zip, "s.zip")) }
        #expect(D.isCorrupted(e), "\(String(describing: e))")
    }

    /// The cap counts raw bytes, NULs included: a body that decodes to zeros (a bomb, a few KiB for MiBs:
    /// 1 MiB deflated, 256 MiB of zstd RLE blocks) fails at 64 KiB instead of decoding to its end. Served
    /// in 8-byte blocks, each decoded chunk stays under 64 KiB (a single larger chunk failed already);
    /// upstream's archive_strncat stopped at the NUL, the string never grew and the whole body decoded.
    @Test(arguments: [8, 93])
    func streamingZipZeroSymlinkBodyFailsFast(method: Int) throws {
        let body = method == 8
            ? [UInt8](try (Data(count: 1 << 20) as NSData).compressed(using: .zlib) as Data)
            : Self.zstdZeros(256 << 20)
        let zip = Self.streamingZip(linkBody: body, method: method, plain: [])
        let started = ContinuousClock.now
        let walk = try Self.zipFirstHeader(zip, block: 8)
        #expect(walk.status == ARCHIVE_FATAL, "\(method): \(walk.status) \(walk.error)")
        #expect(walk.error.contains("oversized link entry"), "\(method): \(walk.error)")
        #expect(walk.served < zip.count, "\(method): read \(walk.served) of \(zip.count) bytes")
        #expect(ContinuousClock.now - started < .seconds(5))
    }

    /// An encrypted symlink (bit 0, traditional PKWARE) with bit 3 keeps upstream's path: its body is not
    /// read as a target at header time (no decryption, no plaintext read): the header reads with an empty
    /// target, as before 0029.
    @Test func streamingZipEncryptedSymlinkWithDataDescriptorIsNotRead() throws {
        let body = [UInt8](repeating: 0x5A, count: 12) + Array("small.txt".utf8)
        var z = E.streamingZipLocal("link", flags: 0x09, method: 0, crc: 0, csize: 0, usize: 0,
                                    extra: E.symlinkExtra)
        z += body + E.le32(0x08074b50) + E.le32(0) + E.le32(UInt32(body.count)) + E.le32(9)
        z += E.le32(0x02014b50) + [UInt8](repeating: 0, count: 42)
        let walk = try Self.zipFirstHeader(z)
        #expect(walk.status == ARCHIVE_OK || walk.status == ARCHIVE_WARN, "\(walk.status) \(walk.error)")
        #expect(walk.type == 0o120000)
        #expect((walk.link ?? "") == "", "\(String(describing: walk.link))")
    }

    /// A damaged data-descriptor symlink body (bad CRC) fails rather than reading as a link. Stored, the
    /// descriptor is found by its CRC, so the body runs on to the end; deflated, the CRC check fails.
    @Test(arguments: [0, 8])
    func streamingZipSymlinkBadCRCFails(method: Int) async throws {
        let target = Array("small.txt".utf8)
        let body = method == 0 ? target : [UInt8](try (Data(target) as NSData).compressed(using: .zlib) as Data)
        var z = Self.streamingZip(linkBody: body, method: method, plain: target)
        // Local header 30, name 4, extra 11, the body, the descriptor signature 4: a byte of its CRC32.
        #expect(E.symlinkExtra.count == 11)
        z[30 + 4 + 11 + body.count + 4] ^= 0x5A
        let url = D.write(z, "s.zip")
        let e = await D.error { _ = try await Archive.open(at: url) }
        #expect(D.isCorrupted(e), "\(String(describing: e))")
    }
}
