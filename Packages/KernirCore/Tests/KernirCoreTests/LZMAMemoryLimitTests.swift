import CLZMA
import CLibArchive
import Foundation
import Testing
@testable import KernirCore

/// Kernir patch 0026: liblzma decoders run under a process-wide memory limit (kernir_lzma_memlimit_get; 257 MiB here
/// unless a test pins another, see `withLimit`) in every reader that uses them (xz and lzip filters, 7z LZMA1/LZMA2,
/// zipx xz and lzma, xar xz and lzma); 0027 holds 7z PPMd models to it. Upstream passed UINT64_MAX or used
/// lzma_raw_decoder with no limit, so a few-KB file declaring a 1.5 GiB dictionary had liblzma allocate it: on iOS
/// and in the Quick Look extension that is a jetsam kill. Each input here is a 64 KiB sample encoded with a 1 MiB
/// dictionary whose declared dictionary is then patched: decoding needs no more than the real one, so a declared
/// dictionary up to 256 MiB still reads (positive controls) and anything over the limit is refused as `.corrupted`.
/// Only the error is asserted: an untouched 1.5 GiB malloc stays virtual, so memory use proves nothing here.
@Suite("LZMA decoder memory limit", .serialized, .timeLimit(.minutes(2)))
struct LZMAMemoryLimitTests {
    static let message = KERNIR_LZMA_MEMLIMIT_MESSAGE
    static let ppmdMessage = KERNIR_PPMD_MEMLIMIT_MESSAGE
    static let sample = Array(VendoredLZMATests.sample.prefix(64 * 1024))
    static let mib = 1 << 20

    // MARK: - Encoding

    static func le16(_ v: Int) -> [UInt8] { (0..<2).map { UInt8(truncatingIfNeeded: v >> (8 * $0)) } }
    static func le32(_ v: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: v >> (8 * $0)) } }
    static func le64(_ v: Int) -> [UInt8] { (0..<8).map { UInt8(truncatingIfNeeded: v >> (8 * $0)) } }
    static func crc32(_ b: [UInt8]) -> Int { Int(lzma_crc32(b, b.count, 0)) }

    static func options() -> lzma_options_lzma {
        var o = lzma_options_lzma()
        precondition(lzma_lzma_preset(&o, 0) == 0)
        o.dict_size = UInt32(mib)
        return o
    }

    /// `input` (default: the sample) as a raw LZMA1 (with the end marker) or LZMA2 stream, 1 MiB dictionary.
    static func raw(_ id: lzma_vli, _ input: [UInt8] = sample) -> [UInt8] {
        var o = options()
        return withUnsafeMutablePointer(to: &o) { op in
            let filters = [lzma_filter(id: id, options: UnsafeMutableRawPointer(op)), lzma_filter(id: UInt64.max, options: nil)]
            var enc = lzma_stream()
            precondition(lzma_raw_encoder(&enc, filters) == LZMA_OK)
            return VendoredLZMATests.run(&enc, input)!
        }
    }

    /// The sample as a .xz stream (one LZMA2 block, sizes not in the block header, CRC32 check).
    static let xzBase: [UInt8] = {
        var o = options()
        return withUnsafeMutablePointer(to: &o) { op in
            let filters = [lzma_filter(id: VendoredLZMATests.lzma2, options: UnsafeMutableRawPointer(op)),
                           lzma_filter(id: UInt64.max, options: nil)]
            var enc = lzma_stream()
            precondition(lzma_stream_encoder(&enc, filters, LZMA_CHECK_CRC32) == LZMA_OK)
            return VendoredLZMATests.run(&enc, sample)!
        }
    }()

    /// `xzBase` with its LZMA2 dictionary byte set to `props` (28: 64 MiB, 32: 256 MiB, 33: 384 MiB, 37: 1.5 GiB)
    /// and the block header CRC32 recomputed.
    static func xz(props: UInt8) -> [UInt8] {
        var b = xzBase
        precondition(b[13] == 0x00 && b[14] == 0x21 && b[15] == 0x01, "unexpected xz block header")
        b[16] = props
        let size = (Int(b[12]) + 1) * 4
        b.replaceSubrange((12 + size - 4)..<(12 + size), with: le32(crc32(Array(b[12..<(12 + size - 4)]))))
        return b
    }

    /// LZMA1 properties: lc 3, lp 0, pb 2 and the dictionary size.
    static func lzma1Props(_ dict: Int) -> [UInt8] { [0x5D] + le32(dict) }

    // MARK: - Containers

    static func lzip(dictLog: UInt8) -> [UInt8] {
        let data = raw(VendoredLZMATests.lzma1)
        return Array("LZIP".utf8) + [1, dictLog] + data + le32(crc32(sample)) + le64(sample.count)
            + le64(6 + data.count + 20)
    }

    /// A plain 7z header for one file "a" (the sample) in one folder (`folder`: its coders through its unpack sizes)
    /// whose one packed stream of `packSize` bytes starts `packPos` bytes after the signature header.
    static func sevenZipHeader(packPos: Int = 0, packSize: Int, folder: [UInt8]) -> [UInt8] {
        let n = SevenZipNameLimitTests.number
        var h: [UInt8] = [0x01, 0x04, 0x06] + n(packPos) + n(1) + [0x09] + n(packSize) + [0x00]
        h += [0x07, 0x0B] + n(1) + [0x00] + folder + [0x00]
        h += [0x08, 0x0A, 0x01] + le32(crc32(sample)) + [0x00]
        h += [0x00]
        h += [0x05] + n(1) + [0x11] + n(5) + [0x00, 0x61, 0x00, 0x00, 0x00] + [0x00, 0x00]
        return h
    }

    /// A folder of one coder (`coder` id, `props`) that unpacks to the sample.
    static func coderFolder(coder: [UInt8], props: [UInt8]) -> [UInt8] {
        let n = SevenZipNameLimitTests.number
        return n(1) + [UInt8(coder.count) | 0x20] + coder + n(props.count) + props + [0x0C] + n(sample.count)
    }

    /// A 7z with one file "a" in one folder of one coder (`coder` id, `props`).
    static func sevenZip(coder: [UInt8], props: [UInt8], packed: [UInt8]) -> [UInt8] {
        let h = sevenZipHeader(packSize: packed.count, folder: coderFolder(coder: coder, props: props))
        return SevenZipNameLimitTests.signatureHeader(offset: packed.count, size: h.count, crc: UInt32(crc32(h)))
            + packed + h
    }

    /// `plain` zero-padded to 16 bytes and encrypted as 7zAES (AES-256-CBC, key cost 2^6, a fixed IV) under
    /// `password`, and the 7zAES coder properties.
    static func aes(_ plain: [UInt8], password: String) -> (packed: [UInt8], props: [UInt8]) {
        var p = kernir_7zaes_params()
        p.cycles_power = 6
        withUnsafeMutableBytes(of: &p.iv) { for i in 0..<16 { $0[i] = UInt8(0x40 + i) } }
        var key = [UInt8](repeating: 0, count: Int(KERNIR_7ZAES_KEY_SIZE))
        precondition(kernir_7zaes_derive_key(&p, password, &key) == 0)
        let padded = plain + [UInt8](repeating: 0, count: (16 - plain.count % 16) % 16)
        var cbc = kernir_7zaes_cbc()
        let iv = withUnsafeBytes(of: &p.iv) { Array($0) }
        precondition(kernir_7zaes_cbc_init(&cbc, 1, key, iv) == 0)
        var encrypted = [UInt8](repeating: 0, count: padded.count)
        precondition(kernir_7zaes_cbc_update(&cbc, padded, padded.count, &encrypted) == 0)
        kernir_7zaes_cbc_release(&cbc)
        var props = [UInt8](repeating: 0, count: 34)
        let size = kernir_7zaes_encode_props(&p, &props)
        return (encrypted, Array(props.prefix(size)))
    }

    /// A [7zAES, LZMA2] folder as 7-Zip writes it: the packed stream feeds 7zAES, whose output (the unpadded LZMA2
    /// stream, `lzmaSize` bytes) is bound to LZMA2's input (InIndex 1 <- OutIndex 0); LZMA2 unpacks `unpackSize`.
    static func aesLZMA2Folder(aesProps: [UInt8], lzma2Props: UInt8, lzmaSize: Int, unpackSize: Int) -> [UInt8] {
        let n = SevenZipNameLimitTests.number
        return [0x02, 0x24, 0x06, 0xF1, 0x07, 0x01] + n(aesProps.count) + aesProps + [0x21, 0x21, 0x01, lzma2Props]
            + n(1) + n(0) + [0x0C] + n(lzmaSize) + n(unpackSize)
    }

    /// A 7z whose file "a" is LZMA2 (dictionary byte `props`) under 7zAES with the password "pw"; plain header.
    static func sevenZipEncryptedData(props: UInt8) -> [UInt8] {
        let lzma = raw(VendoredLZMATests.lzma2)
        let (packed, aesProps) = aes(lzma, password: "pw")
        let h = sevenZipHeader(packSize: packed.count, folder: aesLZMA2Folder(
            aesProps: aesProps, lzma2Props: props, lzmaSize: lzma.count, unpackSize: sample.count))
        return SevenZipNameLimitTests.signatureHeader(offset: packed.count, size: h.count, crc: UInt32(crc32(h)))
            + packed + h
    }

    /// A 7z whose file "a" is plain LZMA2 (1 MiB) and whose header is LZMA2 (dictionary byte `props`) under 7zAES
    /// with the password "pw" (`-mhe=on`): a kEncodedHeader pointing at the packed header after the data.
    static func sevenZipEncryptedHeader(props: UInt8) -> [UInt8] {
        let n = SevenZipNameLimitTests.number
        let data = raw(VendoredLZMATests.lzma2)
        let header = sevenZipHeader(packSize: data.count, folder: coderFolder(coder: [0x21], props: [16]))
        let lzma = raw(VendoredLZMATests.lzma2, header)
        let (packed, aesProps) = aes(lzma, password: "pw")
        let encoded: [UInt8] = [0x17, 0x06] + n(data.count) + n(1) + [0x09] + n(packed.count) + [0x00]
            + [0x07, 0x0B] + n(1) + [0x00]
            + aesLZMA2Folder(aesProps: aesProps, lzma2Props: props, lzmaSize: lzma.count, unpackSize: header.count)
            + [0x00, 0x00]
        return SevenZipNameLimitTests.signatureHeader(offset: data.count + packed.count, size: encoded.count,
                                                      crc: UInt32(crc32(encoded))) + data + packed + encoded
    }

    /// The sample as libarchive's 7z writer stores it with PPMd (one folder, plain header): the packed PPMd stream
    /// and the coder properties (order, then the model size, little-endian).
    static let ppmdBase: (packed: [UInt8], props: [UInt8]) = {
        let url = Fixtures.tempDir().appendingPathComponent("ppmd.7z")
        withUTF8CType {
            let a = archive_write_new()
            defer { archive_write_free(a) }
            precondition(archive_write_set_format_7zip(a) == ARCHIVE_OK)
            precondition(archive_write_set_format_option(a, "7zip", "compression", "ppmd") == ARCHIVE_OK)
            precondition(archive_write_open_filename(a, url.path) == ARCHIVE_OK)
            let e = archive_entry_new()
            defer { archive_entry_free(e) }
            archive_entry_copy_pathname(e, "a")
            archive_entry_set_filetype(e, UInt32(S_IFREG))
            archive_entry_set_size(e, Int64(sample.count))
            precondition(archive_write_header(a, e) == ARCHIVE_OK)
            precondition(sample.withUnsafeBytes { archive_write_data(a, $0.baseAddress, $0.count) } == sample.count)
            precondition(archive_write_close(a) == ARCHIVE_OK)
        }
        let file = [UInt8](try! Data(contentsOf: url))
        let offset = file[12..<20].reversed().reduce(0) { $0 << 8 | Int($1) }
        let header = Array(file[(32 + offset)...])
        let coder: [UInt8] = [0x23, 0x03, 0x04, 0x01, 0x05]
        guard let at = (0...(header.count - coder.count - 5)).first(where: {
            Array(header[$0..<($0 + coder.count)]) == coder
        }) else { preconditionFailure("no PPMd coder in the written 7z header") }
        return (Array(file[32..<(32 + offset)]), Array(header[(at + coder.count)..<(at + coder.count + 5)]))
    }()

    /// The PPMd 7z with the declared model size `size` (the stream was coded with a smaller one).
    static func sevenZipPPMd(size: Int) -> [UInt8] {
        sevenZip(coder: [0x03, 0x04, 0x01], props: [ppmdBase.props[0]] + le32(size), packed: ppmdBase.packed)
    }

    /// An .lzma (LZMA_Alone) stream of the sample: properties with the declared dictionary `dict`, an unknown size
    /// and raw LZMA1 with the end marker.
    static func lzmaAlone(dict: Int) -> [UInt8] {
        lzma1Props(dict) + le64(-1) + raw(VendoredLZMATests.lzma1)
    }

    /// A zip with one entry "a" of `method` (95: xz, 14: lzma) whose stored bytes are `data`.
    static func zip(method: Int, flags: Int, data: [UInt8]) -> [UInt8] {
        let name = Array("a".utf8)
        let common = le16(flags) + le16(method) + le32(0) + le32(crc32(sample)) + le32(data.count)
            + le32(sample.count) + le16(name.count) + le16(0)
        let local = le32(0x0403_4B50) + le16(63) + common + name
        let central = le32(0x0201_4B50) + le16(63) + le16(63) + common + le16(0) + le16(0) + le16(0) + le32(0)
            + le32(0) + name
        let eocd = le32(0x0605_4B50) + le16(0) + le16(0) + le16(1) + le16(1) + le32(central.count)
            + le32(local.count + data.count) + le16(0)
        return local + data + central + eocd
    }

    /// The zipx lzma method's data: version, properties size, properties, then raw LZMA1 with the end marker.
    static func zipLZMA(dict: Int) -> [UInt8] {
        zip(method: 14, flags: 0x02, data: [0x09, 0x14] + le16(5) + lzma1Props(dict) + raw(VendoredLZMATests.lzma1))
    }

    /// A xar with one file "a" whose heap is `heap` (`encoding`: application/x-xz, or application/x-lzma for an
    /// LZMA_Alone stream).
    static func xar(heap: [UInt8], encoding: String = "application/x-xz") throws -> [UInt8] {
        var toc = XarTOCLimitTests.TOC()
        toc.add("<file id=\"1\"><name>a</name><type>file</type><data><length>\(heap.count)</length>"
            + "<offset>0</offset><size>\(sample.count)</size><encoding style=\"\(encoding)\"/></data></file>")
        let url = try XarTOCLimitTests.write(toc)
        return Array(try Data(contentsOf: url)) + heap
    }

    // MARK: - Reading

    /// Every entry's data through `ReadSession` (the reader Kernir uses), concatenated; or the error it threw.
    static func extract(_ bytes: [UInt8], name: String, password: String? = nil) throws
        -> Result<[UInt8], ArchiveError> {
        let url = Fixtures.tempDir().appendingPathComponent(name)
        try Data(bytes).write(to: url)
        do throws(ArchiveError) {
            let session = try ReadSession(url: url, password: password)
            var out: [UInt8] = []
            while try session.nextHeader() != nil {
                while let block = try session.readBlock() { out += block.buffer }
            }
            return .success(out)
        } catch {
            return .failure(error)
        }
    }

    static func describe(_ r: Result<[UInt8], ArchiveError>) -> String {
        switch r {
        case .success(let d): "read \(d.count) bytes"
        case .failure(let e): "\(e)"
        }
    }

    static func expectReads(_ bytes: [UInt8], name: String, password: String? = nil,
                            sourceLocation: SourceLocation = #_sourceLocation) throws {
        let r = try extract(bytes, name: name, password: password)
        #expect((try? r.get()) == sample, "\(describe(r))", sourceLocation: sourceLocation)
    }

    static func expectRefused(_ bytes: [UInt8], name: String, message: String = message,
                              sourceLocation: SourceLocation = #_sourceLocation) throws {
        let r = try extract(bytes, name: name)
        guard case .failure(.corrupted(let m)) = r else {
            Issue.record("not refused as .corrupted: \(describe(r))", sourceLocation: sourceLocation)
            return
        }
        #expect(m.contains(message), "\(m)", sourceLocation: sourceLocation)
    }

    /// `Archive.open` with the right password, which checks it by decoding (`verifySevenZipPassword`, or the
    /// encrypted header itself): nil if it opened, else the error.
    static func openError(_ bytes: [UInt8], name: String, password: String) async throws -> (any Error)? {
        let url = Fixtures.tempDir().appendingPathComponent(name)
        try Data(bytes).write(to: url)
        do {
            _ = try await Archive.open(at: url, password: password)
            return nil
        } catch {
            return error
        }
    }

    /// Runs `body` with the process-wide limit at `limit` (libarchive's 257 MiB default unless given), then puts
    /// the previous one back. `installed` runs first, so the first read elsewhere cannot replace the pin mid-test
    /// (this process is the macOS test runner, whose own limit is up to 1600 MiB).
    static func withLimit(_ limit: UInt64 = LZMAMemoryLimit.defaultLimit,
                          _ body: () async throws -> Void) async rethrows {
        _ = LZMAMemoryLimit.installed
        let saved = LZMAMemoryLimit.current
        LZMAMemoryLimit.set(limit)
        defer { LZMAMemoryLimit.set(saved) }
        try await body()
    }

    // MARK: - Tests

    @Test("xz: a declared dictionary up to 256 MiB reads", arguments: [UInt8(28), 32])
    func xzWithinLimit(props: UInt8) async throws {
        try await Self.withLimit {
            try Self.expectReads(Self.xz(props: props), name: "a.xz")
        }
    }

    @Test("xz: a declared dictionary over the limit is refused", arguments: [UInt8(33), 37])
    func xzOverLimit(props: UInt8) async throws {
        try await Self.withLimit {
            try Self.expectRefused(Self.xz(props: props), name: "a.xz")
        }
    }

    @Test("lzip: 1 MiB and 256 MiB dictionaries read, 512 MiB is refused")
    func lzip() async throws {
        try await Self.withLimit {
            try Self.expectReads(Self.lzip(dictLog: 20), name: "a.lz")
            try Self.expectReads(Self.lzip(dictLog: 28), name: "a.lz")
            try Self.expectRefused(Self.lzip(dictLog: 29), name: "a.lz")
        }
    }

    @Test("7z LZMA1: 1 MiB reads, 1.5 GiB is refused")
    func sevenZipLZMA1() async throws {
        try await Self.withLimit {
            let packed = Self.raw(VendoredLZMATests.lzma1)
            let coder: [UInt8] = [0x03, 0x01, 0x01]
            try Self.expectReads(Self.sevenZip(coder: coder, props: Self.lzma1Props(Self.mib), packed: packed),
                                 name: "a.7z")
            try Self.expectRefused(Self.sevenZip(coder: coder, props: Self.lzma1Props(3 << 29), packed: packed),
                                   name: "a.7z")
        }
    }

    @Test("7z LZMA2: 1 MiB and 256 MiB read, 384 MiB and 1.5 GiB are refused")
    func sevenZipLZMA2() async throws {
        try await Self.withLimit {
            let packed = Self.raw(VendoredLZMATests.lzma2)
            try Self.expectReads(Self.sevenZip(coder: [0x21], props: [16], packed: packed), name: "a.7z")
            try Self.expectReads(Self.sevenZip(coder: [0x21], props: [32], packed: packed), name: "a.7z")
            try Self.expectRefused(Self.sevenZip(coder: [0x21], props: [33], packed: packed), name: "a.7z")
            try Self.expectRefused(Self.sevenZip(coder: [0x21], props: [37], packed: packed), name: "a.7z")
        }
    }

    /// The refusal is damage, not a wrong password: `verifySevenZipPassword` (encrypted data) and the encrypted
    /// header decode both map an undecodable first entry or header to `.wrongPassword` unless the coder failure is
    /// one no password changes.
    @Test("7z under 7zAES: a dictionary over the limit is .corrupted, not a wrong password",
          arguments: ["data", "header"])
    func sevenZipEncrypted(part: String) async throws {
        try await Self.withLimit {
            func file(_ props: UInt8) -> [UInt8] {
                part == "data" ? Self.sevenZipEncryptedData(props: props)
                    : Self.sevenZipEncryptedHeader(props: props)
            }
            let control = try await Self.openError(file(16), name: "a.7z", password: "pw")
            #expect(control == nil, "\(String(describing: control))")
            try Self.expectReads(file(16), name: "a.7z", password: "pw")
            let error = try await Self.openError(file(37), name: "a.7z", password: "pw")
            guard case .corrupted(let m)? = error as? ArchiveError else {
                Issue.record("not refused as .corrupted: \(String(describing: error))")
                return
            }
            #expect(m.contains(Self.message), "\(m)")
        }
    }

    @Test("7z PPMd: the written model size reads, a 1.5 GiB model is refused")
    func sevenZipPPMd() async throws {
        try await Self.withLimit {
            #expect(Self.ppmdBase.props[0] == 6)
            #expect(Array(Self.ppmdBase.props[1...]) == Self.le32(16 * Self.mib))
            try Self.expectReads(Self.sevenZipPPMd(size: 16 * Self.mib), name: "a.7z")
            try Self.expectRefused(Self.sevenZipPPMd(size: 3 << 29), name: "a.7z", message: Self.ppmdMessage)
        }
    }

    /// 7-Zip's PPMd -mx9 preset is 256 MiB (PpmdEncoder.cpp: MemSize = 1 << (level + 19)), just under the
    /// 257 MiB limit; the first byte over the limit is refused.
    @Test("7z PPMd: a 256 MiB model (7-Zip -mx9) reads, 257 MiB + 1 byte is refused")
    func sevenZipPPMdBoundary() async throws {
        try await Self.withLimit(257 << 20) {
            try Self.expectReads(Self.sevenZipPPMd(size: 256 * Self.mib), name: "a.7z")
            try Self.expectRefused(Self.sevenZipPPMd(size: 257 * Self.mib + 1), name: "a.7z",
                                   message: Self.ppmdMessage)
        }
    }

    @Test(".lzma: a 128 MiB dictionary (the most the lzma bidder takes) reads")
    func lzmaAlone() async throws {
        try await Self.withLimit {
            try Self.expectReads(Self.lzmaAlone(dict: Self.mib), name: "a.lzma")
            try Self.expectReads(Self.lzmaAlone(dict: 128 * Self.mib), name: "a.lzma")
        }
    }

    @Test("zipx xz: the encoded dictionary reads, 384 MiB and 1.5 GiB are refused")
    func zipXZ() async throws {
        try await Self.withLimit {
            try Self.expectReads(Self.zip(method: 95, flags: 0, data: Self.xzBase), name: "a.zip")
            try Self.expectRefused(Self.zip(method: 95, flags: 0, data: Self.xz(props: 33)), name: "a.zip")
            try Self.expectRefused(Self.zip(method: 95, flags: 0, data: Self.xz(props: 37)), name: "a.zip")
        }
    }

    @Test("zipx lzma: 1 MiB reads, 384 MiB and 1.5 GiB are refused")
    func zipLZMA() async throws {
        try await Self.withLimit {
            try Self.expectReads(Self.zipLZMA(dict: Self.mib), name: "a.zip")
            try Self.expectRefused(Self.zipLZMA(dict: 384 * Self.mib), name: "a.zip")
            try Self.expectRefused(Self.zipLZMA(dict: 3 << 29), name: "a.zip")
        }
    }

    @Test("xar xz: the encoded dictionary reads, 1.5 GiB is refused")
    func xarXZ() async throws {
        try await Self.withLimit {
            try Self.expectReads(Self.xar(heap: Self.xzBase), name: "a.xar")
            try Self.expectRefused(Self.xar(heap: Self.xz(props: 37)), name: "a.xar")
        }
    }

    @Test("xar lzma: 1 MiB reads, 1.5 GiB is refused")
    func xarLZMA() async throws {
        try await Self.withLimit {
            try Self.expectReads(Self.xar(heap: Self.lzmaAlone(dict: Self.mib), encoding: "application/x-lzma"),
                                 name: "a.xar")
            try Self.expectRefused(Self.xar(heap: Self.lzmaAlone(dict: 3 << 29), encoding: "application/x-lzma"),
                                   name: "a.xar")
        }
    }

    @Test("the limit: iOS and app extensions 257 MiB, the macOS app a quarter of RAM within 257...1600 MiB",
          arguments: [
              (false, true, 64, 257), (true, false, 64, 257), (true, true, 64, 257),
              (false, false, 36, 1600), (false, false, 8, 1600), (false, false, 4, 1024), (false, false, 1, 257),
          ] as [(Bool, Bool, UInt64, UInt64)])
    func limitForProcess(isAppExtension: Bool, isIOS: Bool, ramGiB: UInt64, mib: UInt64) {
        #expect(lzmaMemoryLimit(isAppExtension: isAppExtension, isIOS: isIOS, physicalMemory: ramGiB << 30)
                == mib << 20)
    }

    @Test("the first read installs this process's limit (the macOS test runner: a quarter of RAM, 257...1600 MiB)")
    func installedLimit() {
        _ = LZMAMemoryLimit.installed
        #if os(macOS)
        let isIOS = false
        #else
        let isIOS = true
        #endif
        #expect(LZMAMemoryLimit.current == lzmaMemoryLimit(
            isAppExtension: false, isIOS: isIOS, physicalMemory: ProcessInfo.processInfo.physicalMemory))
    }

    /// The macOS app's ceiling: a 384 MiB dictionary reads, 2 GiB is still refused (1.5 GiB is not decoded here:
    /// within the limit liblzma would really allocate it).
    @Test("at 1600 MiB: xz 384 MiB reads, 7z LZMA2 2 GiB is refused")
    func macOSAppCeiling() async throws {
        try await Self.withLimit(1600 << 20) {
            try Self.expectReads(Self.xz(props: 33), name: "a.xz")
            let packed = Self.raw(VendoredLZMATests.lzma2)
            try Self.expectRefused(Self.sevenZip(coder: [0x21], props: [38], packed: packed), name: "a.7z")
        }
    }
}
