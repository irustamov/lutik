import Foundation
import CLibArchive
import Testing
@testable import KernirCore

/// `ArchiveReading.test`: the no-write integrity pass (issue #5). Lines starting "ITEST" record what damaged
/// corpus files actually report.
struct IntegrityTestTests {
    static func fixture(_ rel: String) -> URL { ReaderListingTests.fixture(rel) }

    /// The regular files: no directory, symlink or device.
    static func dataPaths(_ r: LibArchiveReader) -> [String] {
        r.entries.filter { !$0.isDirectory && !r.nonRegularPaths.contains($0.path) }.map(\.path)
    }

    /// Every regular file is either checked or affected, never both; the report names nothing else.
    static func expectAccounted(_ report: ArchiveTestReport, _ r: LibArchiveReader,
                                sourceLocation: SourceLocation = #_sourceLocation) {
        let data = Set(dataPaths(r))
        let affected = report.affectedPaths.intersection(data)
        #expect(report.checkedCount + affected.count == data.count, "\(report)", sourceLocation: sourceLocation)
        #expect(report.affectedPaths.isSubset(of: data), "names a non-regular path: \(report)",
                sourceLocation: sourceLocation)
        let rows = report.failures.flatMap { [$0.path] + $0.sameBlockPaths } + report.notChecked
        #expect(rows.count == Set(rows).count, "a path named twice: \(report)", sourceLocation: sourceLocation)
    }

    static func describe(_ r: ArchiveTestReport) -> String {
        "checked \(r.checkedCount), failures \(r.failures.map { "\($0.path) \($0.error) +\($0.sameBlockPaths)" }), "
            + "notChecked \(r.notChecked)"
    }

    static func engineArchive(_ format: ArchiveFormat, files: [(String, Data)], name: String,
                              options: ArchiveWriteOptions? = nil) async throws -> URL {
        let dir = Fixtures.tempDir()
        for (path, data) in files { Fixtures.makeFiles([path: data], in: dir) }
        let dest = Fixtures.tempDir().appendingPathComponent(name)
        let top = Set(files.map { String($0.0.split(separator: "/")[0]) }).sorted()
        let changes = ArchiveChangeSet(additions: top.map {
            .init(sourceURL: dir.appendingPathComponent($0), destinationDirectory: "")
        })
        try await ArchiveWriter.write(source: nil, changes: changes, format: format, to: dest, options: options)
        return dest
    }

    static let sample: [(String, Data)] = [
        ("a/one.txt", Data(String(repeating: "alpha line\n", count: 3000).utf8)),
        ("a/two.bin", Data((0..<40_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 7) })),
        ("b.txt", Data(String(repeating: "bravo ", count: 5000).utf8)),
        ("c.txt", Data("short".utf8)),
    ]

    // MARK: - Coverage

    @Test func coverageByFormat() {
        for f in ArchiveFormat.allCases {
            let c = LibArchiveReader.integrityCoverage(for: f)
            switch f {
            case .tar: #expect(c == .headersOnly)
            case .iso, .cpio: #expect(c == ArchiveIntegrityCoverage.none)
            default: #expect(c == .dataChecksums, "\(f)")
            }
        }
    }

    // MARK: - Clean archives

    @Test(arguments: [(ArchiveFormat.zip, "c.zip"), (.sevenZip, "c.7z"), (.tar, "c.tar"), (.tarGzip, "c.tar.gz")])
    func cleanEngineArchiveIsClean(_ format: ArchiveFormat, _ name: String) async throws {
        let url = try await Self.engineArchive(format, files: Self.sample, name: name)
        let r = try await LibArchiveReader.open(at: url, password: nil)
        let report = try await r.test(progress: nil)
        #expect(report.isClean, "\(Self.describe(report))")
        #expect(report.checkedCount == Self.sample.count)
        #expect(report.coverage == LibArchiveReader.integrityCoverage(for: format))
        // Through the public existential too.
        let viaAPI = try await Archive.open(at: url, password: nil).test(progress: nil)
        #expect(viaAPI == report)
    }

    @Test(arguments: ["zip/aes256.zip", "7z/encrypted-data.7z"])
    func encryptedFixtureWithPasswordIsClean(_ rel: String) async throws {
        let r = try await LibArchiveReader.open(at: Self.fixture(rel), password: "kernir")
        let report = try await r.test(progress: nil)
        #expect(report.isClean, "\(Self.describe(report))")
        #expect(report.checkedCount == Self.dataPaths(r).count)
        let none = try await LibArchiveReader.open(at: Self.fixture(rel), password: nil)
        if rel.hasPrefix("7z/") {
            // Its empty.txt is an empty stream outside the encrypted folder and reads cleanly, so some entry was
            // read: password rows, no throw.
            let report = try await none.test(progress: nil)
            #expect(report.checkedCount == 1 && !report.failures.isEmpty
                    && report.failures.allSatisfy { $0.error == .passwordRequired }, "\(Self.describe(report))")
            Self.expectAccounted(report, none)
        } else {
            await #expect(throws: ArchiveError.passwordRequired) { _ = try await none.test(progress: nil) }
        }
    }

    /// Without a password, a zip whose encrypted entries come first still reads its plain entries: each encrypted
    /// one is a `.passwordRequired` row of its own; nothing throws.
    @Test func mixedEncryptionWithoutPasswordGivesPasswordRows() async throws {
        let r = try await LibArchiveReader.open(at: Self.fixture("zip/mixed-encryption.zip"), password: nil)
        let report = try await r.test(progress: nil)
        let encrypted = ["docs/nested/deep/data.bin", "docs/notes.txt", "docs/readme.md", "hello.txt"]
        #expect(Set(report.failures.map(\.path)) == Set(encrypted), "\(Self.describe(report))")
        #expect(report.failures.allSatisfy { $0.error == .passwordRequired && $0.sameBlockPaths.isEmpty })
        #expect(report.checkedCount == 2 && report.notChecked.isEmpty)   // empty.txt, plain.txt
        Self.expectAccounted(report, r)
    }

    /// A part that cannot be opened when the session opens: libarchive's bidders seek over every part, and the
    /// failed switch leaves an empty stream that ends (EOF, no error) before the first header. Nothing was read,
    /// so the pass throws `.io`; it never returns a report with nothing checked and no failure.
    @Test func unreadableVolumeBeforeTheFirstEntryThrowsIO() async throws {
        let dir = try MultiVolumeTests.copySet("rar4-files")
        let last = dir.appendingPathComponent("rar4-files.part6.rar")
        defer {
            chmod(last.path, 0o644)
            try? FileManager.default.removeItem(at: dir)
        }
        let r = try await LibArchiveReader.open(at: dir.appendingPathComponent("rar4-files.part1.rar"), password: nil)
        #expect(chmod(last.path, 0) == 0)
        do {
            let report = try await r.test(progress: nil)
            Issue.record("no throw: \(Self.describe(report))")
        } catch {
            if case ArchiveError.io = error {} else { Issue.record("not .io: \(error)") }
        }
    }

    /// A part that becomes unreadable after the session opened, once the first entry was read: a `.io` row, not a
    /// throw (libarchive itself says "Truncated ZIP file data"). The set is larger than libarchive's read-ahead (the
    /// small rar4-files set is read whole at open), and the unreadable part holds only the second file's data.
    @Test func unreadableLaterVolumeIsARowAfterTheFirstEntry() async throws {
        let files = [("one.bin", DamagedEncryptedZipTests.randomData(3_000_000)),
                     ("two.bin", DamagedEncryptedZipTests.randomData(3_000_000))]
        let src = Fixtures.tempDir()
        for (path, data) in files { Fixtures.makeFiles([path: data], in: src) }
        let folder = Fixtures.tempDir()
        defer {
            try? FileManager.default.removeItem(at: src)
            try? FileManager.default.removeItem(at: folder)
        }
        let parts = try await ArchiveWriter.writeVolumes(
            source: nil, changes: ArchiveChangeSet(additions: files.map {
                .init(sourceURL: src.appendingPathComponent($0.0), destinationDirectory: "")
            }), format: .zip, into: folder, baseName: "lv",
            options: ArchiveWriteOptions(method: .store, volumeSize: ArchiveWriteOptions.minimumVolumeSize))
        try #require(parts.count >= 6, "\(parts.map(\.lastPathComponent))")
        let middle = parts[4]   // bytes 4 MB..5 MB: inside two.bin
        defer { chmod(middle.path, 0o644) }
        let r = try await LibArchiveReader.open(at: parts[0], password: nil)
        let report = try r.integrityTest(progress: nil) { () throws(ArchiveError) -> ReadSession in
            let session = try r.makeSession()
            #expect(chmod(middle.path, 0) == 0)
            return session
        }
        print("ITEST split zip, part 5 unreadable after open: \(Self.describe(report))")
        #expect(report.checkedCount == 1, "\(Self.describe(report))")
        #expect(report.failures.map(\.path) == ["two.bin"])
        if case .io = report.failures.first?.error {} else { Issue.record("not .io: \(Self.describe(report))") }
        Self.expectAccounted(report, r)
    }

    // MARK: - Damage

    @Test func badCRCZipFailsOnlyTheDamagedEntry() async throws {
        let r = try await LibArchiveReader.open(at: Self.fixture("corrupt/bad-crc.zip"), password: nil)
        let report = try await r.test(progress: nil)
        #expect(report.failures.map(\.path) == ["docs/notes.txt"], "\(Self.describe(report))")
        if case .corrupted = report.failures.first?.error {} else { Issue.record("\(Self.describe(report))") }
        #expect(report.failures.first?.sameBlockPaths == [])
        #expect(report.notChecked.isEmpty)
        #expect(report.checkedCount == Self.dataPaths(r).count - 1)
        Self.expectAccounted(report, r)
    }

    @Test func badCRC7zAndLzhNameTheDamagedEntry() async throws {
        for (rel, path) in [("corrupt/bad-crc.7z", "docs/notes.txt"), ("corrupt/bad-crc.lzh", "\u{6F22}\u{5B57}.txt")] {
            let r = try await LibArchiveReader.open(at: Self.fixture(rel), password: nil)
            let report = try await r.test(progress: nil)
            #expect(report.affectedPaths.contains(path), "\(rel): \(Self.describe(report))")
        }
    }

    @Test func tamperedAESAuthenticationCodeIsCorrupted() async throws {
        typealias D = DamagedEncryptedZipTests
        var files = (1...4).map { ("f\($0).bin", D.randomData(3000)) }
        files.append(("small.txt", Data("short secret".utf8)))
        var z = try await D.engineZip(files, encryption: .aes256, method: .store)
        let small = D.layout(z).entries[4]
        try #require(D.aesVendorVersion(z, cd: small.cd) == 2)
        z[D.dataStart(z, local: small.local) + 18] ^= 0x01
        let r = try await LibArchiveReader.open(at: D.write(z), password: D.password)
        let report = try await r.test(progress: nil)
        #expect(report.failures.map(\.path) == ["small.txt"], "\(Self.describe(report))")
        #expect(D.isCorrupted(report.failures.first?.error))
        #expect(report.checkedCount == 4 && report.notChecked.isEmpty)
    }

    @Test(arguments: ["third-party/rar/rar5-encrypted-mixed.rar", "third-party/rar/rar4-encrypted-mixed.rar"])
    func undecryptableRAREntriesAreFailures(_ rel: String) async throws {
        let r = try await LibArchiveReader.open(at: Self.fixture(rel), password: "password")
        let report = try await r.test(progress: nil)
        #expect(report.failures == [ArchiveTestFailure(path: "b.txt", error: .unsupportedEncryption(.rar), sameBlockPaths: []),
                                    ArchiveTestFailure(path: "d.txt", error: .unsupportedEncryption(.rar), sameBlockPaths: [])],
                "\(Self.describe(report))")
        #expect(report.checkedCount == 2 && report.notChecked.isEmpty)
    }

    // MARK: - Folding

    /// Deterministic word text: deflate stores it mostly as literals, and copies of it as back-references.
    static func words(_ count: Int, seed: UInt64) -> String {
        var x = seed
        let vocabulary = ["kernir", "lutik", "archive", "folder", "entry", "block", "solid", "stream", "check", "data"]
        return (0..<count).map { _ in
            x = x &* 6364136223846793005 &+ 1442695040888963407
            return vocabulary[Int(x >> 60) % vocabulary.count]
        }.joined(separator: " ")
    }

    /// An engine-written 7z is one solid folder. With deflate, damage in a.txt spoils the copies of it (b, c)
    /// as CRC mismatches (ARCHIVE_FAILED, not fatal): one row. An LZMA2 folder fails fatally instead
    /// ("Decompression failed"), and the rest of the folder is notChecked.
    @Test func damagedSolid7zFoldsIntoOneRow() async throws {
        let a = Self.words(3000, seed: 7)
        let files = [("a.txt", Data(a.utf8)), ("b.txt", Data((a + " b").utf8)), ("c.txt", Data((a + " c").utf8))]
        let url = try await Self.engineArchive(.sevenZip, files: files, name: "s.7z",
                                               options: ArchiveWriteOptions(method: .deflate))
        let original = [UInt8](try Data(contentsOf: url))
        var folded = false
        for offset in stride(from: 32 + 400, to: min(original.count - 200, 32 + 4000), by: 300) {
            var b = original
            b[offset] ^= 0x10
            let damaged = DamagedEncryptedZipTests.write(b, "s\(offset).7z")
            guard let r = try? await LibArchiveReader.open(at: damaged, password: nil) else {
                print("ITEST solid 7z flip \(offset): open throws")
                continue
            }
            let report = try await r.test(progress: nil)
            print("ITEST solid 7z flip \(offset): \(Self.describe(report))")
            Self.expectAccounted(report, r)
            if report.failures.contains(where: { !$0.sameBlockPaths.isEmpty }) { folded = true }
        }
        #expect(folded, "no flip produced a folded row")

        let lzma = try await Self.engineArchive(.sevenZip, files: Self.sample, name: "l.7z")
        var b = [UInt8](try Data(contentsOf: lzma))
        b[40] ^= 0x55
        let r = try await LibArchiveReader.open(at: DamagedEncryptedZipTests.write(b, "l.7z"), password: nil)
        let report = try await r.test(progress: nil)
        print("ITEST solid LZMA2 7z flip 40: \(Self.describe(report))")
        #expect(!report.isClean)
        Self.expectAccounted(report, r)
    }

    /// Two 7z folders (7-Zip `-ms=<n>f`), folder 1 damaged. Extraction of folder 2's files never decodes folder 1
    /// (libarchive jumps straight to their folder), so they extract; test() must agree and leave them out of
    /// `affectedPaths`.
    @Test(arguments: [2, 24])
    func damagedFirst7zFolderAgreesWithExtract(_ perFolder: Int) async throws {
        guard try SevenZip.required() != nil else { return }
        let first = (1...perFolder).map { "a\($0).txt" }
        let second = (1...perFolder).map { "b\($0).txt" }
        var files: [String: Data] = [:]
        for n in first + second { files[n] = Data(String(repeating: "\(n) content line\n", count: 2000).utf8) }
        let url = try SevenZip.make("f.7z", files: files,
                                    args: ["-m0=lzma2", "-ms=\(perFolder)f", "-mtc=off", "-mta=off"])
        var b = [UInt8](try Data(contentsOf: url))
        b[32 + 20] ^= 0x55   // packed streams start after the 32-byte signature header; folder 1 is first
        let r = try await LibArchiveReader.open(at: DamagedEncryptedZipTests.write(b, "f-damaged.7z"), password: nil)
        let report = try await r.test(progress: nil)
        print("ITEST 7z \(perFolder) files per folder, folder 1 damaged: \(Self.describe(report))")
        #expect(!report.affectedPaths.isDisjoint(with: first))
        Self.expectAccounted(report, r)
        let out = Fixtures.tempDir()
        defer { try? FileManager.default.removeItem(at: out) }
        var extracted = true
        do {
            try await r.extract(second, to: out, progress: nil)
        } catch {
            extracted = false
            print("ITEST 7z \(perFolder) files per folder: extract of folder 2 throws \(error)")
        }
        #expect(extracted, "folder 2 no longer extracts on its own")
        if extracted {
            for n in second { #expect(try Data(contentsOf: out.appendingPathComponent(n)) == files[n], "\(n)") }
        }
        // After the fatal "Decompression failed" in folder 1, test() resumes in a fresh session past the folder.
        #expect(extracted == report.affectedPaths.isDisjoint(with: second), "\(Self.describe(report))")
        #expect(report.affectedPaths.isDisjoint(with: second), "\(Self.describe(report))")
        #expect(report.checkedCount == perFolder, "\(Self.describe(report))")
        #expect(report.failures.count == 1, "\(Self.describe(report))")
    }

    /// Three 7z folders, the middle one damaged: test() resumes past it, so folders 1 and 3 are checked and only
    /// folder 2's files are affected, as extraction finds.
    @Test func damagedMiddle7zFolderLeavesTheOthersChecked() async throws {
        let groups = ["a", "b", "c"].map { p in (1...2).map { "\(p)\($0).txt" } }
        guard let made = try Self.folders7z("m.7z", names: Array(groups.joined()), solid: "-ms=2f") else { return }
        let files = made.files
        try #require(made.sizes.count == 3 && made.sizes[1] > 40, "folder sizes \(made.sizes)")
        var b = made.bytes
        b[made.starts[1] + 20] ^= 0x55
        let r = try await LibArchiveReader.open(at: DamagedEncryptedZipTests.write(b, "m-damaged.7z"), password: nil)
        let report = try await r.test(progress: nil)
        print("ITEST 7z three folders, folder 2 damaged: \(Self.describe(report))")
        Self.expectAccounted(report, r)
        #expect(report.affectedPaths == Set(groups[1]), "\(Self.describe(report))")
        #expect(report.checkedCount == 4, "\(Self.describe(report))")
        #expect(report.failures.count == 1, "\(Self.describe(report))")
        // Each undamaged folder extracts on its own (one session skipping folder 2 would decode it).
        for g in [groups[0], groups[2]] {
            let out = Fixtures.tempDir()
            defer { try? FileManager.default.removeItem(at: out) }
            try await r.extract(g, to: out, progress: nil)
            for n in g { #expect(try Data(contentsOf: out.appendingPathComponent(n)) == files[n], "\(n)") }
        }
    }

    // MARK: - Review follow-ups (S2b)

    /// A failed open of an archive with no regular file names nothing: the error is rethrown, never a row on a
    /// folder or a symlink.
    @Test func corruptedOpenWithoutRegularFilesRethrows() async throws {
        let url = try await Self.engineArchive(.zip, files: [("d/", Data())], name: "d.zip")
        let r = try await LibArchiveReader.open(at: url, password: nil)
        #expect(Self.dataPaths(r).isEmpty && !r.entries.isEmpty)
        #expect(throws: ArchiveError.corrupted("x")) {
            _ = try r.integrityTest(progress: nil) { () throws(ArchiveError) -> ReadSession in throw .corrupted("x") }
        }
    }

    /// The part probe never blocks on a FIFO swapped in for the archive, and reports the swap as a change on disk.
    @Test(.timeLimit(.minutes(1))) func fifoSwappedInForThePartIsChangedOnDisk() async throws {
        let dir = Fixtures.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("s.zip")
        try FileManager.default.copyItem(at: try await Self.engineArchive(.zip, files: Self.sample, name: "s.zip"),
                                         to: url)
        let r = try await LibArchiveReader.open(at: url, password: nil)
        #expect(LibArchiveReader.unreadablePart(of: [url], stamps: r.stamps) == nil)
        try FileManager.default.removeItem(at: url)
        #expect(mkfifo(url.path, 0o644) == 0)
        #expect(LibArchiveReader.unreadablePart(of: [url], stamps: nil) == nil)   // opens without a writer
        #expect(LibArchiveReader.unreadablePart(of: [url], stamps: r.stamps) == .io("archive changed on disk"))
    }

    /// libarchive only warns when a zip's local header and central directory disagree on an entry's CRC-32, and
    /// checks the data against the local value: the entry reads cleanly, yet it is reported as damage.
    @Test func inconsistentZipCRCIsCorrupted() async throws {
        typealias D = DamagedEncryptedZipTests
        var z = try await D.engineZip([("a.txt", Data("alpha".utf8)), ("b.txt", Data("bravo".utf8))],
                                      encryption: .none, method: .store)
        let b = D.layout(z).entries[1]
        for k in 0..<4 { z[b.local + 14 + k] = z[b.cd + 16 + k] }   // the local CRC-32 is the right one
        z[b.cd + 16] ^= 0x01
        let r = try await LibArchiveReader.open(at: D.write(z, "icrc.zip"), password: nil)
        let report = try await r.test(progress: nil)
        #expect(report.failures.map(\.path) == ["b.txt"], "\(Self.describe(report))")
        #expect(report.failures.first?.error == .corrupted("Inconsistent CRC32 values"))
        #expect(report.checkedCount == 1 && report.notChecked.isEmpty)
        Self.expectAccounted(report, r)
    }

    /// A size mismatch warning comes after the CRC one and replaces its message: a central directory whose CRC-32
    /// and uncompressed size both differ from the local header's is still damage.
    @Test func inconsistentZipCRCAndSizeIsCorrupted() async throws {
        typealias D = DamagedEncryptedZipTests
        var z = try await D.engineZip([("a.txt", Data("alpha".utf8)), ("b.txt", Data("bravo".utf8))],
                                      encryption: .none, method: .store)
        let b = D.layout(z).entries[1]
        // The local CRC-32 and sizes are the right ones (the local header may defer them to a data descriptor).
        for k in 0..<12 { z[b.local + 14 + k] = z[b.cd + 16 + k] }
        z[b.cd + 16] ^= 0x01   // CRC-32
        z[b.cd + 24] ^= 0x01   // uncompressed size
        let r = try await LibArchiveReader.open(at: D.write(z, "icrcsize.zip"), password: nil)
        let report = try await r.test(progress: nil)
        print("ITEST zip CRC and size inconsistent: \(Self.describe(report))")
        #expect(report.failures.map(\.path) == ["b.txt"], "\(Self.describe(report))")
        if case .corrupted(let m)? = report.failures.first?.error {
            #expect(m.hasPrefix("Inconsistent "), "\(m)")
        } else {
            Issue.record("not .corrupted: \(Self.describe(report))")
        }
        #expect(report.checkedCount == 1 && report.notChecked.isEmpty)
        Self.expectAccounted(report, r)
    }

    /// A seekable zip built from bytes, every entry deflated. `descriptor`: general-purpose bit 3, a zero CRC-32
    /// and sizes in the local header, the real ones in a signed data descriptor after the data. `zip64`: version
    /// 45, 0xFFFFFFFF sizes and offset with a zip64 extended information field (0x0001) in both headers (with
    /// `descriptor`, zero local sizes there and 8-byte descriptor sizes), and a zip64 end record and locator before
    /// the 32-bit end record, whose counts and offsets are all ones.
    static func handZip(_ files: [(String, [UInt8])], descriptor: Bool, zip64: Bool) throws -> [UInt8] {
        func le16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF)] }
        func le32(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8(v >> (8 * $0) & 0xFF) } }
        func le64(_ v: Int) -> [UInt8] { (0..<8).map { UInt8(UInt64(v) >> (8 * UInt64($0)) & 0xFF) } }
        let ones: UInt32 = 0xFFFF_FFFF
        let version = zip64 ? 45 : 20
        let flags = descriptor ? 0x08 : 0
        var z: [UInt8] = []
        var central: [UInt8] = []
        for (name, data) in files {
            let deflated = [UInt8](try (Data(data) as NSData).compressed(using: .zlib) as Data)
            let crc = SyntheticZip.crc32(data)
            let offset = z.count
            let n = Array(name.utf8)
            let localExtra = zip64 ? le16(1) + le16(16) + le64(descriptor ? 0 : data.count)
                + le64(descriptor ? 0 : deflated.count) : []
            let localSize: UInt32 = zip64 ? ones : 0
            z += le32(0x0403_4B50) + le16(version) + le16(flags) + le16(8) + le16(0) + le16(0x21)
            if descriptor {
                z += le32(0) + le32(localSize) + le32(localSize)
            } else {
                z += le32(crc) + (zip64 ? le32(ones) + le32(ones)
                                        : le32(UInt32(deflated.count)) + le32(UInt32(data.count)))
            }
            z += le16(n.count) + le16(localExtra.count) + n + localExtra + deflated
            if descriptor {
                z += le32(0x0807_4B50) + le32(crc)
                z += zip64 ? le64(deflated.count) + le64(data.count)
                           : le32(UInt32(deflated.count)) + le32(UInt32(data.count))
            }
            let cdExtra = zip64 ? le16(1) + le16(24) + le64(data.count) + le64(deflated.count) + le64(offset) : []
            central += le32(0x0201_4B50) + le16(3 << 8 | version) + le16(version) + le16(flags) + le16(8) + le16(0)
                + le16(0x21) + le32(crc)
                + (zip64 ? le32(ones) + le32(ones) : le32(UInt32(deflated.count)) + le32(UInt32(data.count)))
                + le16(n.count) + le16(cdExtra.count) + le16(0) + le16(0) + le16(0) + le32(0o100644 << 16)
                + (zip64 ? le32(ones) : le32(UInt32(offset))) + n + cdExtra
        }
        let cdOffset = z.count
        z += central
        if zip64 {
            let record = z.count
            z += le32(0x0606_4B50) + le64(44) + le16(45) + le16(45) + le32(0) + le32(0) + le64(files.count)
                + le64(files.count) + le64(central.count) + le64(cdOffset)
            z += le32(0x0706_4B50) + le32(0) + le64(record) + le32(1)
            z += le32(0x0605_4B50) + le16(0) + le16(0) + le16(0xFFFF) + le16(0xFFFF) + le32(ones) + le32(ones) + le16(0)
        } else {
            z += le32(0x0605_4B50) + le16(0) + le16(0) + le16(files.count) + le16(files.count)
                + le32(UInt32(central.count)) + le32(UInt32(cdOffset)) + le16(0)
        }
        return z
    }

    /// Valid zips with data descriptors (general-purpose bit 3) and with zip64 fields are clean: the local header
    /// leaves the CRC-32 and sizes to the descriptor or the zip64 field, never an "Inconsistent" warning.
    @Test(arguments: [(true, false), (false, true), (true, true)])
    func descriptorAndZip64ZipsAreClean(_ descriptor: Bool, _ zip64: Bool) async throws {
        // (false, false), a plain zip, is every fixture zip's case: covered by the clean-fixture tests.
        let files: [(String, [UInt8])] = [
            ("one.txt", Array(Self.words(3000, seed: 1).utf8)),
            ("two.bin", (0..<40_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 7) }),
            ("three.txt", Array("three".utf8)),
        ]
        let z = try Self.handZip(files, descriptor: descriptor, zip64: zip64)
        let r = try await LibArchiveReader.open(at: DamagedEncryptedZipTests.write(z, "hand.zip"), password: nil)
        #expect(Set(Self.dataPaths(r)) == Set(files.map(\.0)), "\(r.entries.map(\.path))")
        let report = try await r.test(progress: nil)
        print("ITEST hand zip descriptor \(descriptor) zip64 \(zip64): \(Self.describe(report))")
        #expect(report.failures.isEmpty, "\(Self.describe(report))")
        #expect(report.notChecked.isEmpty && report.checkedCount == files.count, "\(Self.describe(report))")
        let out = Fixtures.tempDir()
        defer { try? FileManager.default.removeItem(at: out) }
        try await r.extract(files.map(\.0), to: out, progress: nil)
        for (name, data) in files {
            #expect(try Data(contentsOf: out.appendingPathComponent(name)) == Data(data), "\(name)")
        }
    }

    // MARK: - 7z folders built by 7-Zip

    static func lines(_ n: String) -> Data { Data(String(repeating: "\(n) content line\n", count: 2000).utf8) }

    /// The packed streams of a 7z with a plain header (7-Zip `-mhc=off`): Header, MainStreamsInfo, PackInfo
    /// (packPos, count, Size, sizes). Nil when the header does not start that way.
    static func packedStreams7z(_ b: [UInt8]) -> (start: Int, sizes: [Int])? {
        guard b.count >= 32 else { return nil }
        var i = 32 + (12..<20).reduce(0) { $0 | Int(b[$1]) << (8 * ($1 - 12)) }
        func byte() -> UInt8? {
            guard i >= 0, i < b.count else { return nil }
            defer { i += 1 }
            return b[i]
        }
        // 7z NUMBER: the first byte's leading 1 bits count the little-endian bytes that follow.
        func number() -> Int? {
            guard let first = byte() else { return nil }
            var mask: UInt8 = 0x80, value = 0
            for k in 0..<8 {
                if first & mask == 0 { return value | Int(first & (mask &- 1)) << (8 * k) }
                guard let next = byte() else { return nil }
                value |= Int(next) << (8 * k)
                mask >>= 1
            }
            return value
        }
        guard byte() == 0x01, byte() == 0x04, byte() == 0x06, let packPos = number(), let count = number(),
              count > 0, count < 10_000, byte() == 0x09 else { return nil }
        var sizes: [Int] = []
        for _ in 0..<count {
            guard let s = number() else { return nil }
            sizes.append(s)
        }
        return (32 + packPos, sizes)
    }

    /// A 7z of `names` (content `lines`) by 7-Zip: LZMA2 (or `method`), plain header, one thread, `solid`
    /// ("-ms=2f", "-ms=off"). `links` (name -> target) are names stored as symlinks (`-snl`), added in `names` order.
    /// `starts[k]` is folder k's packed offset (one pack stream per LZMA2 or copy folder). Nil, with a printed reason,
    /// when 7-Zip is missing or its header is not the plain layout `packedStreams7z` reads (another 7-Zip version).
    static func folders7z(_ name: String, names: [String], solid: String, links: [String: String] = [:],
                          method: String = "-m0=lzma2") throws
        -> (bytes: [UInt8], starts: [Int], sizes: [Int], files: [String: Data])? {
        guard let tool = try SevenZip.required() else { return nil }
        var files: [String: Data] = [:]
        for n in names where links[n] == nil { files[n] = lines(n) }
        let args = [method, solid, "-mtc=off", "-mta=off", "-mmt=off", "-mhc=off"]
        let url: URL
        if links.isEmpty {
            url = try SevenZip.make(name, files: files, args: args)
        } else {
            let dir = Fixtures.tempDir()
            Fixtures.makeFiles(files, in: dir)
            for (link, target) in links {
                try FileManager.default.createSymbolicLink(atPath: dir.appendingPathComponent(link).path,
                                                           withDestinationPath: target)
            }
            try Fixtures.run(tool.path, ["a", "-t7z", "-bd", "-y", "-snl"] + args + [name] + names, cwd: dir,
                             env: ["LC_ALL": "en_US.UTF-8"])
            url = dir.appendingPathComponent(name)
        }
        let b = [UInt8](try Data(contentsOf: url))
        guard let packed = packedStreams7z(b) else {
            print("ITEST skip \(name): this 7-Zip's header is not the plain PackInfo layout the test reads")
            return nil
        }
        var starts: [Int] = []
        var at = packed.start
        for s in packed.sizes {
            starts.append(at)
            at += s
        }
        return (b, starts, packed.sizes, files)
    }

    /// Rewrites a 7z's NextHeaderCRC and StartHeaderCRC after an edit of its header.
    static func fix7zHeaderCRCs(_ b: inout [UInt8]) {
        func field(_ r: Range<Int>) -> Int { r.reduce(0) { $0 | Int(b[$1]) << (8 * ($1 - r.lowerBound)) } }
        let next = 32 + field(12..<20), size = field(20..<28)
        let headerCRC = SevenZipAESReadTests.crc32(Data(b[next..<(next + size)]))
        for k in 0..<4 { b[28 + k] = UInt8(truncatingIfNeeded: headerCRC >> (8 * k)) }
        let startCRC = SevenZipAESReadTests.crc32(Data(b[12..<32]))
        for k in 0..<4 { b[8 + k] = UInt8(truncatingIfNeeded: startCRC >> (8 * k)) }
    }

    /// Renames `from` to `to` (same UTF-16 length) in a plain 7z header, so `from` becomes an earlier header with
    /// `to`'s path: a losing duplicate. Then damages folder `folder` (when given) 20 bytes into its packed stream.
    static func losingDuplicate7z(_ made: (bytes: [UInt8], starts: [Int], sizes: [Int], files: [String: Data]),
                                  from: String, to: String, folder: Int?) throws -> [UInt8] {
        var b = made.bytes
        func utf16(_ s: String) -> [UInt8] { s.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] } }
        let old = utf16(from), new = utf16(to)
        try #require(old.count == new.count)
        let next = 32 + (12..<20).reduce(0) { $0 | Int(b[$1]) << (8 * ($1 - 12)) }
        let at = try #require((next..<(b.count - old.count)).first { b[$0..<($0 + old.count)].elementsEqual(old) })
        b.replaceSubrange(at..<(at + old.count), with: new)
        fix7zHeaderCRCs(&b)
        if let folder { b[made.starts[folder] + 20] ^= 0x55 }
        return b
    }

    /// A losing duplicate (an earlier header with the winner's path) first in a damaged 7z folder is skipped
    /// unread, as extraction skips it: only its folder-mate is affected; the folder before it, the folder after
    /// it and the winner are checked, never blamed for its damage. The pass decoded the first folder, so skipping
    /// the loser decodes its folder and fails the next header read: the pass resumes there in a fresh session.
    @Test func losingDuplicateInADamaged7zFolder() async throws {
        let names = ["a1.txt", "a2.txt", "b1.txt", "b2.txt", "c1.txt", "c2.txt"]
        guard let made = try Self.folders7z("dup.7z", names: names, solid: "-ms=2f") else { return }
        try #require(made.sizes.count == 3 && made.sizes[1] > 40, "folder sizes \(made.sizes)")
        // b1.txt becomes a second c2.txt.
        let b = try Self.losingDuplicate7z(made, from: "b1.txt", to: "c2.txt", folder: 1)
        let r = try await LibArchiveReader.open(at: DamagedEncryptedZipTests.write(b, "dup-damaged.7z"), password: nil)
        #expect(r.headerOrdinalByPath["c2.txt"] == 5, "\(r.headerOrdinalByPath)")
        var opens = 0
        let report = try r.integrityTest(progress: nil) { () throws(ArchiveError) -> ReadSession in
            opens += 1
            return try r.makeSession()
        }
        print("ITEST 7z losing duplicate first in a damaged folder, \(opens) opens: \(Self.describe(report))")
        Self.expectAccounted(report, r)
        // The loser's failed skip resumed in a fresh session: no damage elsewhere asks for one.
        #expect(opens >= 2, "\(opens) opens: the loser resume never ran")
        #expect(report.failures.map(\.path) == ["b2.txt"], "\(Self.describe(report))")
        #expect(report.affectedPaths == ["b2.txt"], "\(Self.describe(report))")
        // The loser (a second c2.txt) is no row and no folded path of its own.
        #expect(report.failures.first?.sameBlockPaths.isEmpty == true, "\(Self.describe(report))")
        #expect(report.notChecked.isEmpty, "\(Self.describe(report))")
        #expect(report.checkedCount == 4, "\(Self.describe(report))")
        let b2 = Fixtures.tempDir()
        defer { try? FileManager.default.removeItem(at: b2) }
        await #expect(throws: (any Error).self) { try await r.extract(["b2.txt"], to: b2, progress: nil) }
        for g in [["a1.txt", "a2.txt"], ["c1.txt", "c2.txt"]] {
            let out = Fixtures.tempDir()
            defer { try? FileManager.default.removeItem(at: out) }
            try await r.extract(g, to: out, progress: nil)
            for n in g { #expect(try Data(contentsOf: out.appendingPathComponent(n)) == made.files[n], "\(n)") }
        }
    }

    /// The fresh session for a loser's failed skip cannot open (`.io` after a file was read): the pass ends with
    /// that `.io` as a row on the first file the session was to read, and the files after it are notChecked.
    @Test func ioOpeningAFreshSessionAtALoserIsARow() async throws {
        let names = ["a1.txt", "a2.txt", "b1.txt", "b2.txt", "c1.txt", "c2.txt"]
        guard let made = try Self.folders7z("dupcap.7z", names: names, solid: "-ms=2f") else { return }
        try #require(made.sizes.count == 3 && made.sizes[1] > 40, "folder sizes \(made.sizes)")
        let b = try Self.losingDuplicate7z(made, from: "b1.txt", to: "c2.txt", folder: 1)
        let r = try await LibArchiveReader.open(at: DamagedEncryptedZipTests.write(b, "dupcap-damaged.7z"),
                                                password: nil)
        var opens = 0
        let report = try r.integrityTest(progress: nil) { () throws(ArchiveError) -> ReadSession in
            opens += 1
            guard opens == 1 else { throw .io("no fresh session") }
            return try r.makeSession()
        }
        print("ITEST 7z loser resume without a fresh session: \(Self.describe(report))")
        Self.expectAccounted(report, r)
        #expect(opens == 2, "\(opens) opens")
        #expect(report.failures.map(\.path) == ["b2.txt"], "\(Self.describe(report))")
        #expect(report.failures.first?.error == .io("no fresh session"), "\(Self.describe(report))")
        #expect(report.notChecked == ["c1.txt", "c2.txt"], "\(Self.describe(report))")
        #expect(report.checkedCount == 2, "\(Self.describe(report))")
    }

    /// A probe's fresh session cannot open (`.io`): that `.io` is a row on the probed file, the search ends, and
    /// the files after it are notChecked.
    @Test func ioOpeningAProbeSessionIsARow() async throws {
        let names = (0..<4).map { "f\($0).txt" }
        guard let made = try Self.folders7z("po.7z", names: names, solid: "-ms=off") else { return }
        try #require(made.sizes.count == 4 && made.sizes.allSatisfy { $0 > 40 }, "folder sizes \(made.sizes)")
        var b = made.bytes
        b[made.starts[0] + 20] ^= 0x55
        let r = try await LibArchiveReader.open(at: DamagedEncryptedZipTests.write(b, "po-damaged.7z"), password: nil)
        var opens = 0
        let report = try r.integrityTest(progress: nil) { () throws(ArchiveError) -> ReadSession in
            opens += 1
            guard opens == 1 else { throw .io("probe session gone") }
            return try r.makeSession()
        }
        print("ITEST 7z probe session does not open: \(Self.describe(report))")
        Self.expectAccounted(report, r)
        #expect(opens == 2, "\(opens) opens")
        #expect(report.failures.map(\.path) == ["f0.txt", "f1.txt"], "\(Self.describe(report))")
        #expect(report.failures.last?.error == .io("probe session gone"), "\(Self.describe(report))")
        #expect(report.notChecked == ["f2.txt", "f3.txt"], "\(Self.describe(report))")
        #expect(report.checkedCount == 0, "\(Self.describe(report))")
    }

    /// The fresh session for a loser's failed skip fails to open with damage (not `.io`): a row on the first file
    /// that session was to read (b2.txt, never the loser), and the files after it are notChecked.
    @Test func corruptedOpeningAFreshSessionIsARow() async throws {
        let names = ["a1.txt", "a2.txt", "b1.txt", "b2.txt", "c1.txt", "c2.txt"]
        guard let made = try Self.folders7z("dupco.7z", names: names, solid: "-ms=2f") else { return }
        try #require(made.sizes.count == 3 && made.sizes[1] > 40, "folder sizes \(made.sizes)")
        let b = try Self.losingDuplicate7z(made, from: "b1.txt", to: "c2.txt", folder: 1)
        let r = try await LibArchiveReader.open(at: DamagedEncryptedZipTests.write(b, "dupco-damaged.7z"),
                                                password: nil)
        var opens = 0
        let report = try r.integrityTest(progress: nil) { () throws(ArchiveError) -> ReadSession in
            opens += 1
            guard opens == 1 else { throw .corrupted("fresh session damaged") }
            return try r.makeSession()
        }
        print("ITEST 7z loser resume, fresh session corrupted: \(Self.describe(report))")
        Self.expectAccounted(report, r)
        #expect(opens == 2, "\(opens) opens")
        #expect(report.failures.map(\.path) == ["b2.txt"], "\(Self.describe(report))")
        #expect(report.failures.first?.error == .corrupted("fresh session damaged"), "\(Self.describe(report))")
        #expect(report.failures.first?.sameBlockPaths.isEmpty == true, "\(Self.describe(report))")
        #expect(report.notChecked == ["c1.txt", "c2.txt"], "\(Self.describe(report))")
        #expect(report.checkedCount == 2, "\(Self.describe(report))")
    }

    /// A cancel that lands while a fresh session opens throws `.cancelled`, whether the open itself throws it or
    /// returns a session, and no further session opens.
    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func cancelAtAFreshSessionOpenThrows(_ openThrows: Bool) async throws {
        let names = (0..<4).map { "f\($0).txt" }
        guard let made = try Self.folders7z("pc.7z", names: names, solid: "-ms=off") else { return }
        try #require(made.sizes.count == 4 && made.sizes.allSatisfy { $0 > 40 }, "folder sizes \(made.sizes)")
        var b = made.bytes
        b[made.starts[0] + 20] ^= 0x55
        let r = try await LibArchiveReader.open(at: DamagedEncryptedZipTests.write(b, "pc-damaged.7z"), password: nil)
        final class Box: @unchecked Sendable { var opens = 0 }
        let box = Box()
        let task = Task { () throws -> ArchiveTestReport in
            try r.integrityTest(progress: nil) { () throws(ArchiveError) -> ReadSession in
                box.opens += 1
                if box.opens > 1 {
                    withUnsafeCurrentTask { $0?.cancel() }
                    if openThrows { throw .cancelled }
                }
                return try r.makeSession()
            }
        }
        await #expect(throws: ArchiveError.cancelled) { _ = try await task.value }
        #expect(box.opens == 2, "\(box.opens) opens")
    }

    /// After a loser's failed skip the pass resumes in a fresh session at a symlink in the same damaged folder;
    /// reading the symlink decodes the folder and fails its header read (the 7z known limit). The row names an
    /// unread file of that session, never the last file the previous session read cleanly and counted.
    @Test func symlinkAfterALoserResumeBlamesNoCheckedFile() async throws {
        let names = ["a1.txt", "a2.txt", "a3.txt", "b1.txt", "b1l", "b2.txt", "c1.txt", "c2.txt", "c3.txt"]
        guard let made = try Self.folders7z("dupl.7z", names: names, solid: "-ms=3f", links: ["b1l": "b2.txt"])
        else { return }
        try #require(made.sizes.count == 3 && made.sizes[1] > 40, "folder sizes \(made.sizes)")
        // b1.txt becomes a second c3.txt: the loser, first in folder 1, before the symlink b1l. Listing the damaged
        // copy reads the symlink, so it fails: the listing comes from the undamaged one, the sessions read the other.
        let good = try Self.losingDuplicate7z(made, from: "b1.txt", to: "c3.txt", folder: nil)
        let bad = try Self.losingDuplicate7z(made, from: "b1.txt", to: "c3.txt", folder: 1)
        let damaged = DamagedEncryptedZipTests.write(bad, "dupl-damaged.7z")
        let r = try await LibArchiveReader.open(at: DamagedEncryptedZipTests.write(good, "dupl.7z"), password: nil)
        try #require(r.nonRegularPaths == ["b1l"] && r.headerOrdinalByPath["b1l"] == 4
                     && r.headerOrdinalByPath["c3.txt"] == 8, "\(r.headerOrdinalByPath) \(r.nonRegularPaths)")
        var opens = 0
        let report = try r.integrityTest(progress: nil) { () throws(ArchiveError) -> ReadSession in
            opens += 1
            return try ReadSession(url: damaged, password: nil)
        }
        print("ITEST 7z symlink in a damaged folder after a loser resume, \(opens) opens: \(Self.describe(report))")
        Self.expectAccounted(report, r)
        #expect(opens >= 2, "\(opens) opens: the loser resume never ran")
        #expect(report.affectedPaths.isDisjoint(with: ["a1.txt", "a2.txt", "a3.txt"]), "\(Self.describe(report))")
        #expect(report.failures.map(\.path) == ["b2.txt"], "\(Self.describe(report))")
        #expect(report.notChecked == ["c1.txt", "c2.txt", "c3.txt"], "\(Self.describe(report))")
        #expect(report.checkedCount == 3, "\(Self.describe(report))")
    }

    /// Single-file 7z folders f0, f1, f2 and f4 damaged. After f0 fails, the probes find f1 and f2 failing, then
    /// the doubling probe jumps over the clean f3 to f4: that is not the next file, so its equal damage is a row of
    /// its own, never folded into f0's. f3, never probed, stays notChecked.
    @Test func nonAdjacent7zProbeFailureIsARowOfItsOwn() async throws {
        let names = (0..<10).map { "f\($0).txt" }
        guard let made = try Self.folders7z("p.7z", names: names, solid: "-ms=off") else { return }
        try #require(made.sizes.count == 10 && made.sizes.allSatisfy { $0 > 40 }, "folder sizes \(made.sizes)")
        var b = made.bytes
        for k in [0, 1, 2, 4] { b[made.starts[k] + 20] ^= 0x55 }
        let r = try await LibArchiveReader.open(at: DamagedEncryptedZipTests.write(b, "p-damaged.7z"), password: nil)
        let report = try await r.test(progress: nil)
        print("ITEST 7z f0-f2 and f4 damaged: \(Self.describe(report))")
        Self.expectAccounted(report, r)
        #expect(report.failures.contains { $0.path == "f4.txt" }, "\(Self.describe(report))")
        #expect(report.failures.first?.path == "f0.txt", "\(Self.describe(report))")
        #expect(report.affectedPaths == Set(["f0.txt", "f1.txt", "f2.txt", "f3.txt", "f4.txt"]),
                "\(Self.describe(report))")
        #expect(report.notChecked == ["f3.txt"], "\(Self.describe(report))")
        #expect(report.checkedCount == 5, "\(Self.describe(report))")
    }

    /// Non-solid 7z (`-ms=off`, copy: damage is a CRC mismatch, not fatal) with f0 and f1 damaged back to back:
    /// each is its own folder, so each is a row of its own with equal messages, never folded.
    @Test func backToBackNonSolid7zCRCErrorsAreRowsOfTheirOwn() async throws {
        let names = (0..<4).map { "f\($0).txt" }
        guard let made = try Self.folders7z("ns.7z", names: names, solid: "-ms=off", method: "-m0=copy") else { return }
        try #require(made.sizes.count == 4 && made.sizes.allSatisfy { $0 > 40 }, "folder sizes \(made.sizes)")
        var b = made.bytes
        for k in [0, 1] { b[made.starts[k] + 20] ^= 0x55 }
        let r = try await LibArchiveReader.open(at: DamagedEncryptedZipTests.write(b, "ns-damaged.7z"), password: nil)
        let report = try await r.test(progress: nil)
        print("ITEST non-solid 7z f0 and f1 bad CRC: \(Self.describe(report))")
        Self.expectAccounted(report, r)
        #expect(report.failures.map(\.path) == ["f0.txt", "f1.txt"], "\(Self.describe(report))")
        #expect(report.failures.allSatisfy { $0.sameBlockPaths.isEmpty }, "\(Self.describe(report))")
        #expect(report.notChecked.isEmpty && report.checkedCount == 2, "\(Self.describe(report))")
    }

    /// Patch 0030: `kernir_read_7zip_entry_folder` gives each header's folder (two files per folder here), -1 past
    /// the last header and for a handle not reading 7zip.
    @Test func sevenZipEntryFolderAccessor() throws {
        let names = (0..<6).map { "f\($0).txt" }
        guard let made = try Self.folders7z("fa.7z", names: names, solid: "-ms=2f") else { return }
        let url = DamagedEncryptedZipTests.write(made.bytes, "fa.7z")
        let session = try ReadSession(url: url, password: nil)
        #expect(kernir_read_7zip_entry_folder(session.handle) == -1)
        var folders: [Int64] = []
        while try session.nextHeader() != nil { folders.append(kernir_read_7zip_entry_folder(session.handle)) }
        #expect(folders == [0, 0, 1, 1, 2, 2])
        #expect(kernir_read_7zip_entry_folder(session.handle) == -1)
        let zip = try ReadSession(url: Self.fixture("zip/aes256.zip"), password: nil)
        _ = try zip.nextHeader()
        #expect(kernir_read_7zip_entry_folder(zip.handle) == -1)
    }

    /// An engine-written 7z (no 7-Zip CLI needed): an empty file and directories have no folder (-1), the one
    /// data file is in folder 0.
    @Test func sevenZipEntryFolderOfEmptyFileAndDirectory() async throws {
        let dir = Fixtures.tempDir()
        Fixtures.makeFiles(["proj/data.txt": Self.lines("data.txt"), "proj/empty": Data(), "proj/d/": Data()], in: dir)
        let dest = WriterTests.destination("folders.7z")
        try await ArchiveWriter.write(source: nil, changes: WriterTests.adding(dir.appendingPathComponent("proj")),
                                      format: .sevenZip, to: dest)
        let session = try ReadSession(url: dest, password: nil)
        var folders: [String: Int64] = [:]
        while let entry = try session.nextHeader() {
            let name = try #require(EntryNameDecoder.pathname(of: entry))
            folders[name.hasSuffix("/") ? String(name.dropLast()) : name] = kernir_read_7zip_entry_folder(session.handle)
        }
        #expect(folders == ["proj": -1, "proj/d": -1, "proj/empty": -1, "proj/data.txt": 0], "\(folders)")
    }

    /// A probe whose read fails because its part no longer opens records that `.io` on the probed file instead of
    /// dropping it. Sessions after the first read a copy that is deleted once open.
    @Test func probeIOFailureIsARow() async throws {
        let names = (0..<4).map { "f\($0).txt" }
        guard let made = try Self.folders7z("io.7z", names: names, solid: "-ms=off") else { return }
        try #require(made.sizes.count == 4 && made.sizes.allSatisfy { $0 > 40 }, "folder sizes \(made.sizes)")
        var b = made.bytes
        for k in [0, 1] { b[made.starts[k] + 20] ^= 0x55 }
        let damaged = DamagedEncryptedZipTests.write(b, "io-damaged.7z")
        let r = try await LibArchiveReader.open(at: damaged, password: nil)
        let dir = Fixtures.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let bytes = Data(b)
        var opens = 0
        let report = try r.integrityTest(progress: nil) { () throws(ArchiveError) -> ReadSession in
            opens += 1
            guard opens > 1 else { return try ReadSession(url: damaged, password: nil) }
            let copy = dir.appendingPathComponent("copy\(opens).7z")
            guard FileManager.default.createFile(atPath: copy.path, contents: bytes) else {
                throw .io("could not write \(copy.path)")
            }
            let session = try ReadSession(url: copy, password: nil)
            try? FileManager.default.removeItem(at: copy)
            return session
        }
        print("ITEST 7z probe on a deleted part: \(Self.describe(report))")
        Self.expectAccounted(report, r)
        #expect(report.failures.first?.path == "f0.txt", "\(Self.describe(report))")
        let row = try #require(report.failures.first { $0.path == "f1.txt" }, "\(Self.describe(report))")
        guard case .io = row.error else {
            Issue.record("f1.txt is not .io: \(Self.describe(report))")
            return
        }
    }

    /// More damaged 7z folders (every other one of 40) than the reopen cap allows: the pass ends, every damaged
    /// file is affected, and at most `maxResumeOpens` (32; each damaged single-file folder takes a probe and a
    /// resume, so 20 of them need 40) sessions open after the first.
    @Test(.timeLimit(.minutes(2))) func reopenCapEndsTheResume() async throws {
        let names = (0..<40).map { String(format: "f%02d.txt", $0) }
        guard let made = try Self.folders7z("cap.7z", names: names, solid: "-ms=off") else { return }
        try #require(made.sizes.count == 40 && made.sizes.allSatisfy { $0 > 40 }, "folder sizes \(made.sizes)")
        var b = made.bytes
        let damaged = stride(from: 0, to: 40, by: 2).map { names[$0] }
        for k in stride(from: 0, to: 40, by: 2) { b[made.starts[k] + 20] ^= 0x55 }
        let r = try await LibArchiveReader.open(at: DamagedEncryptedZipTests.write(b, "cap-damaged.7z"),
                                                password: nil)
        var opens = 0
        let report = try r.integrityTest(progress: nil) { () throws(ArchiveError) -> ReadSession in
            opens += 1
            return try r.makeSession()
        }
        print("ITEST 7z 20 damaged folders, \(opens) opens: \(Self.describe(report))")
        Self.expectAccounted(report, r)
        #expect(LibArchiveReader.maxResumeOpens == 32)
        #expect(opens <= 1 + LibArchiveReader.maxResumeOpens, "\(opens) opens")
        #expect(Set(damaged).isSubset(of: report.affectedPaths), "\(Self.describe(report))")
        #expect(!report.notChecked.isEmpty, "the cap was never reached: \(Self.describe(report))")
        #expect(report.checkedCount > 0, "\(Self.describe(report))")
    }

    /// Probes report progress, so the bar moves while they read and a cancel then stops the test: the handler
    /// cancels on its first call after the first probe session opened, which must come from that probe.
    @Test(.timeLimit(.minutes(1))) func cancelDuringAProbeStops() async throws {
        let names = (0..<4).map { "f\($0).txt" }
        guard let made = try Self.folders7z("c.7z", names: names, solid: "-ms=off") else { return }
        try #require(made.sizes.count == 4 && made.sizes[0] > 40, "folder sizes \(made.sizes)")
        var b = made.bytes
        b[made.starts[0] + 20] ^= 0x55
        let r = try await LibArchiveReader.open(at: DamagedEncryptedZipTests.write(b, "c-damaged.7z"), password: nil)
        final class Box: @unchecked Sendable {
            var opens = 0
            var cancelledAtOpen: Int?
        }
        let box = Box()
        let task = Task { () throws -> ArchiveTestReport in
            try r.integrityTest(progress: { _, _ in
                guard box.opens > 1, box.cancelledAtOpen == nil else { return }
                box.cancelledAtOpen = box.opens
                withUnsafeCurrentTask { $0?.cancel() }
            }) { () throws(ArchiveError) -> ReadSession in
                box.opens += 1
                return try r.makeSession()
            }
        }
        await #expect(throws: ArchiveError.cancelled) { _ = try await task.value }
        #expect(box.cancelledAtOpen == 2, "cancelled at open \(String(describing: box.cancelledAtOpen))")
    }

    /// No stored data checksum, no `.dataChecksums`: an xz stream with check type None (the Compression
    /// framework's) and a zstd frame without a content checksum verify structure only.
    @Test func streamsWithoutAChecksumAreHeadersOnly() async throws {
        let text = Data(String(repeating: "no check here\n", count: 500).utf8)
        let xz = [UInt8](try (text as NSData).compressed(using: .lzma) as Data)
        #expect(xz[7] & 0x0F == 0, "the Compression framework now writes a check")
        let none = DamagedEncryptedZipTests.write(xz, "n.txt.xz")
        #expect(LibArchiveReader.integrityCoverage(for: .xz, urls: [none]) == .headersOnly)
        #expect(LibArchiveReader.integrityCoverage(for: .tarXz, urls: [none]) == .headersOnly)
        let r = try await LibArchiveReader.open(at: none, password: nil)
        #expect(try await r.test(progress: nil).coverage == .headersOnly)

        var zst = [UInt8](try Data(contentsOf: Self.fixture("single/notes.txt.zst")))
        #expect(zst[4] & 0x04 != 0)
        zst[4] &= ~0x04
        zst.removeLast(4)   // the content checksum
        let plain = DamagedEncryptedZipTests.write(zst, "n.txt.zst")
        #expect(LibArchiveReader.integrityCoverage(for: .zstd, urls: [plain]) == .headersOnly)
        let rz = try await LibArchiveReader.open(at: plain, password: nil)
        let zr = try await rz.test(progress: nil)
        #expect(zr.coverage == .headersOnly && zr.isClean, "\(Self.describe(zr))")

        for (rel, format) in [("single/notes.txt.xz", ArchiveFormat.xz), ("tar/basic.tar.xz", .tarXz),
                              ("single/notes.txt.zst", .zstd), ("tar/basic.tar.zst", .tarZstd)] {
            #expect(LibArchiveReader.integrityCoverage(for: format, urls: [Self.fixture(rel)]) == .dataChecksums, "\(rel)")
        }
    }

    /// Only a solid RAR folds equal back-to-back damage into one row.
    @Test func solidRARDetection() throws {
        for (rel, solid) in [("rar5-solid.rar", true), ("rar5-solid-encrypted.rar", true),
                             ("rar4-solid-encrypted.rar", true), ("rar5-stored.rar", false),
                             ("rar5-compressed.rar", false), ("rar4-basic.rar", false), ("rar4-best.rar", false)] {
            #expect(LibArchiveReader.isSolidRAR(at: Self.fixture("third-party/rar/" + rel)) == solid, "\(rel)")
        }
        let sfx = [UInt8](repeating: 0x4D, count: 16)
            + [UInt8](try Data(contentsOf: Self.fixture("third-party/rar/rar5-solid.rar")))
        #expect(LibArchiveReader.isSolidRAR(at: DamagedEncryptedZipTests.write(sfx, "sfx.rar")) == nil)
        #expect(LibArchiveReader.isSolidRAR(at: nil) == nil)
    }

    /// A single compressed stream fails as a whole, the trailer included: tar/basic.tar.gz's listing, read from
    /// corrupt/bad-trailer.tar.gz (same entries, CRC-32 trailer flipped; open itself refuses that file).
    /// (These small fixtures already fail when the session opens: libarchive decodes them to the trailer
    /// while it picks the format.)
    @Test(arguments: [("tar/basic.tar.gz", "corrupt/bad-trailer.tar.gz"), ("tar/basic.tar.xz", "corrupt/bad-check.tar.xz"),
                      ("tar/basic.tar.bz2", "corrupt/bad-trailer.tar.bz2")])
    func badTrailerFailsTheWholeStream(_ good: String, _ bad: String) async throws {
        // Open itself refuses the damaged file (the header walk reads to EOF).
        await #expect { _ = try await Archive.open(at: Self.fixture(bad), password: nil) } throws: {
            if case ArchiveError.corrupted = $0 { true } else { false }
        }
        let r = try await LibArchiveReader.open(at: Self.fixture(good), password: nil)
        let report = try r.integrityTest(progress: nil) { () throws(ArchiveError) -> ReadSession in
            try ReadSession(url: Self.fixture(bad), password: nil)
        }
        print("ITEST \(bad) (session seam): \(Self.describe(report))")
        Self.expectWholeStreamFailure(report, r)
    }

    /// A tar.gz large enough that its trailer is read only after the last header: the pass reads to EOF.
    @Test func badTrailerAfterTheLastHeaderFailsTheWholeStream() async throws {
        let files = (1...3).map { ("r\($0).bin", DamagedEncryptedZipTests.randomData(400_000)) }
        let url = try await Self.engineArchive(.tarGzip, files: files, name: "big.tar.gz")
        var b = [UInt8](try Data(contentsOf: url))
        b[b.count - 8] ^= 0x01   // gzip trailer: CRC-32, then ISIZE
        let bad = DamagedEncryptedZipTests.write(b, "big-bad.tar.gz")
        let r = try await LibArchiveReader.open(at: url, password: nil)
        let report = try r.integrityTest(progress: nil) { () throws(ArchiveError) -> ReadSession in
            try ReadSession(url: bad, password: nil)
        }
        print("ITEST big tar.gz, trailer CRC flipped (session seam): \(Self.describe(report))")
        Self.expectWholeStreamFailure(report, r)
    }

    /// Damage in the middle of one gzip stream: the files reached fold into one row, the ones after the damage
    /// stay `notChecked`, and a symlink is never named.
    @Test func midStreamDamageLeavesUnreachedFilesNotChecked() async throws {
        let src = Fixtures.tempDir()
        let names = (1...8).map { "w\($0).txt" }
        for (i, name) in names.enumerated() {
            Fixtures.makeFiles([name: Data(Self.words(20_000, seed: UInt64(i + 1)).utf8)], in: src)
        }
        try FileManager.default.createSymbolicLink(atPath: src.appendingPathComponent("link").path,
                                                   withDestinationPath: "w1.txt")
        let url = Fixtures.tempDir().appendingPathComponent("mid.tar.gz")
        let changes = ArchiveChangeSet(additions: (names + ["link"]).map {
            .init(sourceURL: src.appendingPathComponent($0), destinationDirectory: "")
        })
        try await ArchiveWriter.write(source: nil, changes: changes, format: .tarGzip, to: url, options: nil)
        let r = try await LibArchiveReader.open(at: url, password: nil)
        #expect(r.nonRegularPaths == ["link"])
        let original = [UInt8](try Data(contentsOf: url))
        var sawNotChecked = false
        for offset in stride(from: original.count / 3, to: original.count / 2, by: 997) {
            var b = original
            b[offset] ^= 0x5A
            let bad = DamagedEncryptedZipTests.write(b, "mid\(offset).tar.gz")
            let report = try r.integrityTest(progress: nil) { () throws(ArchiveError) -> ReadSession in
                try ReadSession(url: bad, password: nil)
            }
            print("ITEST tar.gz flip \(offset) (session seam): \(Self.describe(report))")
            Self.expectAccounted(report, r)
            #expect(!report.failures.isEmpty, "flip \(offset): \(Self.describe(report))")
            guard !report.failures.isEmpty else { continue }
            #expect(report.failures.count == 1 && report.checkedCount == 0)
            #expect(Set(Self.dataPaths(r)).isSubset(of: report.affectedPaths))
            if !report.notChecked.isEmpty { sawNotChecked = true }
        }
        #expect(sawNotChecked, "no flip stopped the stream before its last file")
    }

    /// A plain tar cut inside its end-of-archive blocks: the failed read after the last listed header is a row
    /// of the last file reached, not a clean report.
    @Test func failedReadAfterTheLastHeaderIsARow() async throws {
        let url = try await Self.engineArchive(.tar, files: Self.sample, name: "t.tar")
        let b = [UInt8](try Data(contentsOf: url))
        let lastData = try #require(b.lastIndex { $0 != 0 })
        let cut = Array(b[..<((lastData / 512 + 1) * 512 + 300)])
        let bad = DamagedEncryptedZipTests.write(cut, "t-cut.tar")
        let r = try await LibArchiveReader.open(at: url, password: nil)
        let report = try r.integrityTest(progress: nil) { () throws(ArchiveError) -> ReadSession in
            try ReadSession(url: bad, password: nil)
        }
        print("ITEST tar cut in its end blocks (session seam): \(Self.describe(report))")
        let lastFile = r.headerOrdinalByPath.filter { Self.dataPaths(r).contains($0.key) }.max { $0.value < $1.value }?.key
        #expect(report.failures.map(\.path) == [lastFile].compactMap { $0 }, "\(Self.describe(report))")
        #expect(report.checkedCount == Self.sample.count - 1)
        Self.expectAccounted(report, r)
    }

    static func expectWholeStreamFailure(_ report: ArchiveTestReport, _ r: LibArchiveReader,
                                         sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(report.failures.count == 1, "\(describe(report))", sourceLocation: sourceLocation)
        #expect(report.checkedCount == 0 && report.notChecked.isEmpty, sourceLocation: sourceLocation)
        #expect(Set(dataPaths(r)).isSubset(of: report.affectedPaths), sourceLocation: sourceLocation)
    }

    @Test func hardlinksJoinTheirHolderRow() throws {
        let rows = [ArchiveTestFailure(path: "f", error: .corrupted("x"), sameBlockPaths: [])]
        let (folded, notChecked) = try LibArchiveReader.foldHardlinks(
            failures: rows, notChecked: ["n"], order: ["f", "g", "h", "ok", "n", "m"],
            links: ["g": "f", "h": "g", "m": "n"])
        #expect(folded == [ArchiveTestFailure(path: "f", error: .corrupted("x"), sameBlockPaths: ["g", "h"])])
        #expect(notChecked == ["n", "m"])
    }

    /// A tar hardlink header (type '1', libarchive file type 0) is a listed regular file: read (no data) and
    /// counted as checked when its group is clean, so every regular file is accounted for.
    @Test func cleanTarHardlinkIsChecked() async throws {
        typealias X = ExtractSpecialBitsTests
        let url = try X.craftedTar([("a.txt", .file(0o644)), ("link.txt", .hardlink("a.txt")),
                                    ("b.txt", .file(0o644))], gid: getgid())
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let r = try await LibArchiveReader.open(at: url, password: nil)
        #expect(r.hardlinkTargetByPath["link.txt"] == "a.txt")
        #expect(Set(Self.dataPaths(r)) == ["a.txt", "link.txt", "b.txt"])
        let report = try await r.test(progress: nil)
        #expect(report.isClean, "\(Self.describe(report))")
        #expect(report.checkedCount == 3, "\(Self.describe(report))")
        Self.expectAccounted(report, r)
    }

    /// An empty file read cleanly to its end counts as read: without a password, an encrypted zip whose empty
    /// file is stored unencrypted gives a `.passwordRequired` row and one checked file, not a throw.
    @Test func emptyFileReadCountsAsRead() async throws {
        typealias D = DamagedEncryptedZipTests
        let z = try await D.engineZip([("secret.bin", D.randomData(3000)), ("empty.txt", Data())],
                                      encryption: .aes256)
        let r = try await LibArchiveReader.open(at: D.write(z, "ef.zip"), password: nil)
        let empty = try #require(r.entries.first { $0.path == "empty.txt" })
        try #require(!empty.isEncrypted, "the engine encrypted the empty file; the test needs a plain one")
        let report = try await r.test(progress: nil)
        let row = ArchiveTestFailure(path: "secret.bin", error: .passwordRequired, sameBlockPaths: [])
        #expect(report.failures == [row], "\(Self.describe(report))")
        #expect(report.checkedCount == 1 && report.notChecked.isEmpty)
        Self.expectAccounted(report, r)
    }

    // MARK: - No writes, cancellation

    @Test func testWritesNothing() async throws {
        let url = try await Self.engineArchive(.zip, files: Self.sample, name: "nw.zip")
        let dir = url.deletingLastPathComponent()
        let fm = FileManager.default
        func snapshot(_ d: URL) -> [String] { (try? fm.subpathsOfDirectory(atPath: d.path))?.sorted() ?? [] }
        let r = try await LibArchiveReader.open(at: url, password: nil)
        // Not the shared $TMPDIR/Kernir: every TemporaryExtractionCache in the process lives there, so tests
        // running in parallel change it.
        let before = (snapshot(dir), Fixtures.sha256(url))
        let report = try await r.test(progress: nil)
        #expect(report.isClean)
        #expect(snapshot(dir) == before.0)
        #expect(!fm.fileExists(atPath: r.cache.root.path))
        #expect(Fixtures.sha256(url) == before.1)
    }

    /// A crafted-size test: two 1 GiB sparse sources under a free-space watchdog.
    @Test(.timeLimit(.minutes(2))) func cancelStopsPromptly() async throws {
        let dir = Fixtures.tempDir()
        let destDir = Fixtures.tempDir()
        let free = Self.freeSpace(dir)
        try #require(free > 8 << 30, "needs 8 GiB free")
        try await Self.withFreeSpaceWatchdog(dir, floor: free - (4 << 30), cleanup: [dir, destDir]) {
            // Two 1 GiB sparse files of zeros: little real disk, a small deflated zip, a long read.
            for name in ["z1.bin", "z2.bin"] {
                let path = dir.appendingPathComponent(name).path
                #expect(fm_createSparse(path, size: 1 << 30))
            }
            let dest = destDir.appendingPathComponent("big.zip")
            let changes = ArchiveChangeSet(additions: ["z1.bin", "z2.bin"].map {
                .init(sourceURL: dir.appendingPathComponent($0), destinationDirectory: "")
            })
            try await ArchiveWriter.write(source: nil, changes: changes, format: .zip, to: dest, options: nil)
            let r = try await LibArchiveReader.open(at: dest, password: nil)

            let (started, signal) = AsyncStream<Void>.makeStream()
            let task = Task { try await r.test(progress: { _, _ in signal.yield() }) }
            for await _ in started { break }
            let cancelledAt = ContinuousClock.now
            task.cancel()
            await #expect(throws: ArchiveError.cancelled) { _ = try await task.value }
            #expect(ContinuousClock.now - cancelledAt < .seconds(5))
        }
    }

    static func freeSpace(_ url: URL) -> Int64 {
        (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage ?? 0
    }

    /// Runs `body` while a watchdog checks the free space of `dir`'s volume every 200 ms: below `floor` it records
    /// an issue, cancels `body` and deletes `cleanup`. `cleanup` is deleted at the end either way.
    static func withFreeSpaceWatchdog(_ dir: URL, floor: Int64, cleanup: [URL],
                                      _ body: @escaping @Sendable () async throws -> Void) async throws {
        let work = Task { try await body() }
        let watchdog = Task {
            while !Task.isCancelled {
                if freeSpace(dir) < floor {
                    Issue.record("free space fell under \(floor) bytes: test stopped")
                    work.cancel()
                    for u in cleanup { try? FileManager.default.removeItem(at: u) }
                    return
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        defer {
            watchdog.cancel()
            for u in cleanup { try? FileManager.default.removeItem(at: u) }
        }
        try await work.value
    }
}

/// A sparse file of `size` zero bytes (ftruncate), so the test uses almost no disk.
private func fm_createSparse(_ path: String, size: off_t) -> Bool {
    let fd = open(path, O_CREAT | O_WRONLY | O_TRUNC, 0o644)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    return ftruncate(fd, size) == 0
}
