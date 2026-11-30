import Foundation
import Testing
@testable import KernirCore

/// "Extract Undamaged Items…" (issue #5): every regular file `test()` didn't mark affected extracts cleanly when
/// asked for by its path alone, with its right contents; the damaged ones stay out.
struct ExtractUndamagedTests {
    /// The regular files outside `report.affectedPaths`: what test() vouched for.
    static func checkedPaths(_ report: ArchiveTestReport, _ r: LibArchiveReader) -> [String] {
        IntegrityTestTests.dataPaths(r).filter { !report.affectedPaths.contains($0) }
    }

    static func exists(_ path: String, in dir: URL) -> Bool {
        FileManager.default.fileExists(atPath: dir.appendingPathComponent(path).path)
    }

    /// corrupt/bad-crc.zip: docs/notes.txt fails its CRC; the other files extract and match the manifest.
    @Test(.timeLimit(.minutes(2))) func badCRCZipExtractsEveryCheckedFile() async throws {
        let fixture = try #require(Corpus.fixtures.first { $0.file == "corrupt/bad-crc.zip" })
        let r = try await LibArchiveReader.open(at: fixture.url, password: nil)
        let report = try await r.test(progress: nil)
        #expect(report.affectedPaths == ["docs/notes.txt"], "\(IntegrityTestTests.describe(report))")
        let paths = Self.checkedPaths(report, r)
        #expect(!paths.isEmpty)

        let out = Fixtures.tempDir()
        defer { try? FileManager.default.removeItem(at: out) }
        try await r.extract(paths, to: out, progress: nil)

        let expected = fixture.fileEntries
        #expect(Set(expected.map(\.path)) == Set(paths))
        for entry in expected {
            let url = out.appendingPathComponent(entry.path)
            #expect(try sha256(of: url) == entry.sha256, "\(entry.path)")
        }
        #expect(!Self.exists("docs/notes.txt", in: out))
    }

    /// Two 7z folders (7-Zip `-ms=2f`), folder 1 damaged: test() vouches for folder 2's files, and they
    /// extract by their paths alone with their own contents; folder 1's stay out.
    @Test(.timeLimit(.minutes(2))) func damagedFirst7zFolderLeavesTheSecondFolderExtractable() async throws {
        guard try SevenZip.required() != nil else { return }
        let files = ["a1.txt", "a2.txt", "b1.txt", "b2.txt"].reduce(into: [String: Data]()) {
            $0[$1] = Data(String(repeating: "\($1) content line\n", count: 2000).utf8)
        }
        let url = try SevenZip.make("f.7z", files: files, args: ["-m0=lzma2", "-ms=2f"])
        var b = [UInt8](try Data(contentsOf: url))
        b[32 + 20] ^= 0x55   // packed streams start after the 32-byte signature header; folder 1 is first
        let damaged = DamagedEncryptedZipTests.write(b, "f-damaged.7z")
        let r = try await LibArchiveReader.open(at: damaged, password: nil)
        let report = try await r.test(progress: nil)
        let described = IntegrityTestTests.describe(report)
        #expect(report.affectedPaths.isSuperset(of: ["a1.txt", "a2.txt"]), "\(described)")
        #expect(Set(Self.checkedPaths(report, r)) == ["b1.txt", "b2.txt"], "\(described)")

        let out = Fixtures.tempDir()
        defer { try? FileManager.default.removeItem(at: out) }
        let undamaged = ["b1.txt", "b2.txt"]
        try await r.extract(undamaged, to: out, progress: nil)
        for path in undamaged {
            #expect(try Data(contentsOf: out.appendingPathComponent(path)) == files[path], "\(path)")
        }
        for path in ["a1.txt", "a2.txt"] {
            #expect(!Self.exists(path, in: out), "\(path)")
        }
    }
}
