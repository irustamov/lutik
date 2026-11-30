import Foundation
import Testing
@testable import Kernir
import KernirCore

/// ArchiveTestSummary: the Test Archive result's wording, Copy Report text and the
/// "Extract Undamaged Items…" path list.
struct ArchiveTestSummaryTests {
    private static func summary(_ report: ArchiveTestReport, format: ArchiveFormat = .zip) -> ArchiveTestSummary {
        ArchiveTestSummary(report: report, archiveName: "x.zip", format: format, appName: "Lutik")
    }

    private static func report(failures: [ArchiveTestFailure] = [], notChecked: [String] = [],
                               checked: Int = 5, coverage: ArchiveIntegrityCoverage = .dataChecksums)
        -> ArchiveTestReport {
        ArchiveTestReport(checkedCount: checked, failures: failures, notChecked: notChecked, coverage: coverage)
    }

    private static func failure(_ path: String, _ error: ArchiveError, same: [String] = []) -> ArchiveTestFailure {
        ArchiveTestFailure(path: path, error: error, sameBlockPaths: same)
    }

    private static func entry(_ path: String, folder: Bool = false) -> ArchiveEntry {
        ArchiveEntry(path: path, isDirectory: folder, size: folder ? nil : 1, compressedSize: nil,
                     modificationDate: nil)
    }

    // MARK: - Title and counts

    @Test func cleanReport() {
        let s = Self.summary(Self.report(checked: 12))
        #expect(s.isClean)
        #expect(s.title == "No problems found in “x.zip”")
        #expect(s.checkedLine == "12 items read without errors.")
        #expect(s.damagedLine == nil)
        #expect(s.undecryptableLine == nil)
        #expect(s.notCheckedLine == nil)
        #expect(s.rows.isEmpty)
    }

    @Test func checkedLineUsesThePluralCatalog() {
        #expect(Self.summary(Self.report(checked: 1)).checkedLine == "1 item read without errors.")
    }

    @Test func damagedTitleCountsSameBlockItems() {
        let s = Self.summary(Self.report(failures: [
            Self.failure("a.txt", .corrupted("CRC error"), same: ["b.txt", "c.txt"]),
            Self.failure("d.txt", .corrupted("Truncated input")),
        ]))
        #expect(!s.isClean)
        #expect(s.title == "“x.zip” is damaged")
        #expect(s.damagedLine == "4 items are damaged.")
        #expect(Self.summary(Self.report(failures: [Self.failure("a", .io("x"))])).damagedLine
                == "1 item is damaged.")
    }

    @Test func encryptionFailuresAreNotCalledDamage() {
        let s = Self.summary(Self.report(failures: [
            Self.failure("a", .passwordRequired),
            Self.failure("b", .unsupportedEncryption(.rar)),
        ]))
        #expect(s.title == "Some items in “x.zip” couldn’t be checked")
        #expect(s.damagedLine == nil)
        #expect(s.undecryptableLine == "2 items couldn’t be decrypted.")
    }

    @Test func notCheckedOnlyIsNotDamage() {
        let s = Self.summary(Self.report(notChecked: ["late.bin"]))
        #expect(!s.isClean)
        #expect(s.title == "Some items in “x.zip” couldn’t be checked")
        #expect(s.notCheckedLine == "Not checked: 1 item")
        #expect(Self.summary(Self.report(notChecked: ["a", "b", "c"])).notCheckedLine == "Not checked: 3 items")
    }

    // MARK: - Reasons

    @Test func corruptedReasonDependsOnTheDetail() {
        let checksum = "Checksum doesn’t match"
        let damaged = "Data is damaged or incomplete"
        #expect(ArchiveTestSummary.reason(for: .corrupted("ZIP bad CRC: 0x1234 should be 0x5678")) == checksum)
        #expect(ArchiveTestSummary.reason(for: .corrupted("File CRC error")) == checksum)
        #expect(ArchiveTestSummary.reason(for: .corrupted("Authentication code mismatch")) == checksum)
        #expect(ArchiveTestSummary.reason(for: .corrupted("Header checksum error")) == checksum)
        #expect(ArchiveTestSummary.reason(for: .corrupted("Truncated input file")) == damaged)
        #expect(ArchiveTestSummary.reason(for: .corrupted("")) == damaged)
    }

    @Test func encryptionReasons() {
        #expect(ArchiveTestSummary.reason(for: .wrongPassword) == "Wrong password for this item")
        #expect(ArchiveTestSummary.reason(for: .passwordRequired) == "A password is required for this item")
        #expect(ArchiveTestSummary.reason(for: .unsupportedEncryption(.rar)) == "Encryption not supported")
    }

    @Test func otherErrorsGetAGenericReason() {
        for error: ArchiveError in [.io("EIO"), .entryNotFound("a"), .unsupportedFormat, .notImplemented,
                                    .cancelled, .readOnlyFormat(.rar)] {
            #expect(ArchiveTestSummary.reason(for: error) == "The item couldn’t be read")
        }
    }

    @Test func rowsKeepReportOrderWithSameBlockNote() {
        let s = Self.summary(Self.report(failures: [
            Self.failure("z.txt", .corrupted("CRC error"), same: ["y.txt"]),
            Self.failure("a.txt", .wrongPassword),
            Self.failure("m.txt", .corrupted("x"), same: ["n1", "n2", "n3"]),
        ]))
        #expect(s.rows.map(\.path) == ["z.txt", "a.txt", "m.txt"])
        #expect(s.rows.map(\.reason) == ["Checksum doesn’t match", "Wrong password for this item",
                                         "Data is damaged or incomplete"])
        #expect(s.rows.map(\.sameBlockNote) == ["and 1 more in the same block", nil, "and 3 more in the same block"])
        #expect(s.rows[2].sameBlockPaths == ["n1", "n2", "n3"])
    }

    @Test func repeatedPathsGetDistinctRowIDs() {
        let s = Self.summary(Self.report(failures: [
            Self.failure("dup.txt", .corrupted("CRC error")),
            Self.failure("dup.txt", .corrupted("CRC error")),
            Self.failure("other.txt", .io("EIO")),
        ]))
        #expect(s.rows.map(\.path) == ["dup.txt", "dup.txt", "other.txt"])
        #expect(Set(s.rows.map(\.id)).count == 3)
    }

    // MARK: - Coverage

    @Test func coverageLines() {
        #expect(ArchiveTestSummary.coverageLine(.dataChecksums, format: .zip, archiveName: "x.zip", appName: "Lutik")
                == "Lutik checked every item against the checksums stored in the archive.")
        #expect(ArchiveTestSummary.coverageLine(.headersOnly, format: .tar, archiveName: "x.tar", appName: "Lutik")
                == "TAR stores no checksums for file contents. Lutik checked that every item can be read.")
        #expect(ArchiveTestSummary.coverageLine(.none, format: .iso, archiveName: "x.iso", appName: "Lutik")
                == "ISO stores no checksums. Lutik checked that every item can be read.")
        #expect(Self.summary(Self.report(coverage: .headersOnly), format: .tar).coverageLine
                == "TAR stores no checksums for file contents. Lutik checked that every item can be read.")
    }

    /// A headers-only line for a compressed TAR names only the TAR layer, never "TAR.GZ stores no checksums":
    /// the outer compression may or may not carry its own checksum.
    @Test func headersOnlyLineNamesOnlyTheTARLayerForCompressedTar() {
        for format: ArchiveFormat in [.tar, .tarGzip, .tarBzip2, .tarXz, .tarZstd] {
            #expect(ArchiveTestSummary.coverageLine(.headersOnly, format: format, archiveName: "x.tar.xz",
                                                    appName: "Lutik")
                    == "TAR stores no checksums for file contents. Lutik checked that every item can be read.")
        }
    }

    /// A standalone .xz/.zst without a stored checksum is headers-only too; the line speaks about this file, never
    /// "XZ stores no checksums" (XZ in general can carry one).
    @Test func headersOnlyLineForNonTARNamesTheArchive() {
        for format: ArchiveFormat in [.xz, .zstd] {
            #expect(ArchiveTestSummary.coverageLine(.headersOnly, format: format, archiveName: "notes.txt.xz",
                                                    appName: "Lutik")
                    == "“notes.txt.xz” has no checksums for file contents. Lutik checked that every item can be read.")
        }
        #expect(Self.summary(Self.report(coverage: .headersOnly), format: .xz).coverageLine
                == "“x.zip” has no checksums for file contents. Lutik checked that every item can be read.")
    }

    // MARK: - Copy Report

    @Test func cleanReportText() {
        let s = Self.summary(Self.report(checked: 3, coverage: .headersOnly), format: .tar)
        #expect(s.reportText == """
            No problems found in “x.zip”

            3 items read without errors.

            TAR stores no checksums for file contents. Lutik checked that every item can be read.
            """)
    }

    @Test func damagedReportText() {
        let s = Self.summary(Self.report(failures: [
            Self.failure("docs/notes.txt", .corrupted("ZIP bad CRC"), same: ["docs/a.txt", "docs/b.txt"]),
            Self.failure("secret.txt", .passwordRequired),
        ], notChecked: ["tail/1.bin", "tail/2.bin"], checked: 4))
        #expect(s.reportText == """
            “x.zip” is damaged

            4 items read without errors.
            3 items are damaged.
            1 item couldn’t be decrypted.

            docs/notes.txt: Checksum doesn’t match
                and 2 more in the same block:
                    docs/a.txt
                    docs/b.txt
            secret.txt: A password is required for this item

            Not checked: 2 items
                tail/1.bin
                tail/2.bin

            Lutik checked every item against the checksums stored in the archive.
            """)
    }

    // MARK: - Extract Undamaged Items

    @Test func folderWithOneDamagedFileGivesOnlyTheGoodFile() {
        let entries = [Self.entry("docs", folder: true), Self.entry("docs/bad.txt"), Self.entry("docs/good.txt"),
                       Self.entry("top.txt")]
        let s = Self.summary(Self.report(failures: [Self.failure("docs/bad.txt", .corrupted("CRC error"))]))
        #expect(s.undamagedExtractionPaths(allEntries: entries) == ["docs/good.txt", "top.txt"])
    }

    @Test func emptyFoldersAreIncludedNonEmptyOnesNever() {
        let entries = [Self.entry("empty", folder: true), Self.entry("full", folder: true),
                       Self.entry("full/sub", folder: true), Self.entry("full/sub/ok.txt"),
                       Self.entry("full/emptySub", folder: true), Self.entry("trailing/", folder: true)]
        let s = Self.summary(Self.report())
        #expect(s.undamagedExtractionPaths(allEntries: entries)
                == ["empty", "full/sub/ok.txt", "full/emptySub", "trailing/"])
    }

    @Test func folderHoldingAnAffectedPathMissingFromTheListingIsLeftOut() {
        // Defensive: even if the listing lacked the damaged file, its folder must not be passed.
        let entries = [Self.entry("dir", folder: true)]
        let s = Self.summary(Self.report(notChecked: ["dir/deep/lost.bin"]))
        #expect(s.undamagedExtractionPaths(allEntries: entries).isEmpty)
    }

    @Test func everyAffectedPathIsLeftOut() {
        // Same-block entries, not-checked entries and a hardlink the engine folded in all come from affectedPaths.
        let entries = ["s/1", "s/2", "s/3", "link", "late", "fine"].map { Self.entry($0) }
            + [Self.entry("s", folder: true)]
        let report = Self.report(failures: [Self.failure("s/1", .corrupted("CRC error"), same: ["s/2", "link"]),
                                            Self.failure("s/3", .passwordRequired)],
                                 notChecked: ["late"])
        let s = Self.summary(report)
        #expect(s.affectedPaths == report.affectedPaths)
        #expect(s.undamagedExtractionPaths(allEntries: entries) == ["fine"])
    }

    @Test func nonFolderEntryWithChildrenIsLeftOut() {
        // A crafted listing can keep a file (or symlink) "a" next to "a/b"; extract(paths: ["a"]) would pull in
        // everything under "a", so "a" must never be passed when something lies below it.
        let entries = [Self.entry("a"), Self.entry("a/b"), Self.entry("a/c")]
        let s = Self.summary(Self.report(failures: [Self.failure("a/b", .corrupted("CRC error"))]))
        #expect(s.undamagedExtractionPaths(allEntries: entries) == ["a/c"])
        // Same when only an affected path (missing from the listing) lies below the file.
        let lone = Self.summary(Self.report(notChecked: ["f/lost.bin"]))
        #expect(lone.undamagedExtractionPaths(allEntries: [Self.entry("f"), Self.entry("g")]) == ["g"])
    }

    @Test func decomposedDamagedPathKeepsTheComposedOneOut() {
        let composed = "caf\u{E9}"         // NFC "café"
        let decomposed = "cafe\u{301}"     // NFD "café"
        #expect(Array(composed.unicodeScalars) != Array(decomposed.unicodeScalars))
        // Damaged file in NFD, listing has the NFC spelling: left out.
        let s = Self.summary(Self.report(failures: [Self.failure(decomposed, .corrupted("CRC error"))]))
        #expect(s.undamagedExtractionPaths(allEntries: [Self.entry(composed), Self.entry("ok")]) == ["ok"])
        // Damaged file below an NFD folder: the NFC folder or file of that name, empty in the listing, is left out.
        let below = Self.summary(Self.report(failures: [Self.failure(decomposed + "/x", .corrupted("CRC error"))]))
        #expect(below.undamagedExtractionPaths(allEntries: [Self.entry(composed, folder: true), Self.entry("ok")])
                == ["ok"])
        #expect(below.undamagedExtractionPaths(allEntries: [Self.entry(composed), Self.entry("ok")]) == ["ok"])
    }

    /// `extract` normalizes every given path (EntryPath.normalize: empty, "." and ".." parts dropped, NFC), so the
    /// comparisons must use the same normalized keys or a spelled-differently parent pulls in a damaged child.
    @Test func pathsAreComparedInTheirNormalizedForm() {
        let belowA = Self.summary(Self.report(notChecked: ["a/b"]))
        #expect(belowA.undamagedExtractionPaths(allEntries: [Self.entry("./a"), Self.entry("ok")]) == ["ok"])
        #expect(belowA.undamagedExtractionPaths(allEntries: [Self.entry("/a"), Self.entry("ok")]) == ["ok"])
        #expect(belowA.undamagedExtractionPaths(allEntries: [Self.entry("a//"), Self.entry("ok")]) == ["ok"])
        // "a/./b" is "a/b" itself, and the parent of a damaged "a/b/c".
        #expect(belowA.undamagedExtractionPaths(allEntries: [Self.entry("a/./b"), Self.entry("ok")]) == ["ok"])
        let belowAB = Self.summary(Self.report(failures: [Self.failure("a/b/c", .corrupted("CRC error"))]))
        #expect(belowAB.undamagedExtractionPaths(allEntries: [Self.entry("a/./b"), Self.entry("ok")]) == ["ok"])
        // An affected path spelled "a/" keeps the entry "a" out; an affected "./x/../a" too ("..": dropped).
        let slashed = Self.summary(Self.report(notChecked: ["a/"]))
        #expect(slashed.undamagedExtractionPaths(allEntries: [Self.entry("a"), Self.entry("ok")]) == ["ok"])
        let dotted = Self.summary(Self.report(notChecked: ["./x/../a"]))
        #expect(dotted.undamagedExtractionPaths(allEntries: [Self.entry("x/a"), Self.entry("x"), Self.entry("ok")])
                == ["ok"])
        // A path that normalizes to nothing is never offered; an unaffected odd spelling is returned as spelled.
        let clean = Self.summary(Self.report())
        #expect(clean.undamagedExtractionPaths(allEntries: [Self.entry("."), Self.entry("/"), Self.entry("./c")])
                == ["./c"])
    }

    // MARK: - Extract Undamaged Items… (App/Shared: the Mac sheet and the iOS list)

    @Test func undamagedOfferFollowsDamageEditsAndTheReader() {
        let entries = [Self.entry("docs", folder: true), Self.entry("docs/bad.txt"), Self.entry("docs/good.txt"),
                       Self.entry("top.txt")]
        let damaged = Self.summary(Self.report(failures: [Self.failure("docs/bad.txt", .corrupted("CRC error"))]))
        func offer(_ s: ArchiveTestSummary, unsaved: Bool = false, own: Bool = true) -> ArchiveUndamagedExtraction {
            ArchiveUndamagedExtraction(s, testedEntries: entries, hasUnsavedChanges: unsaved, testedWindowsReader: own)
        }
        #expect(offer(damaged) == .paths(["docs/good.txt", "top.txt"]))
        #expect(offer(damaged).isEnabled && offer(damaged).note == nil)
        #expect(offer(damaged, unsaved: true) == .needsSave)
        #expect(offer(damaged, unsaved: true).note == ArchiveUndamagedExtraction.needsSaveNote)
        #expect(offer(damaged, unsaved: true, own: false) == .readWithEnteredPassword)
        #expect(offer(damaged, own: false).note
                == "Items read with the password you entered can’t be extracted from this window.")
        // Clean, or only password failures: no button.
        #expect(offer(Self.summary(Self.report())) == .unavailable)
        #expect(offer(Self.summary(Self.report(failures: [Self.failure("top.txt", .passwordRequired)]))) == .unavailable)
        // Every entry affected (single-stream damage): no button, whatever else.
        let all = Self.summary(Self.report(failures: [Self.failure("docs/bad.txt", .corrupted("xz"),
                                                                   same: ["docs/good.txt", "top.txt"])]))
        #expect(offer(all, unsaved: true, own: false) == .unavailable)
        #expect(!offer(all).showsButton)
    }

    /// The model's files and empty folders among the offer, as it spells them, once; a model changed, saved or
    /// replaced since the test is no longer current.
    @MainActor @Test func undamagedPathsAndTheTestedModel() throws {
        let nfc = "docs/caf\u{E9}.txt", nfd = "docs/cafe\u{301}.txt"
        let reader = FakeReader(entries: [Self.entry("docs", folder: true), Self.entry(nfc),
                                          Self.entry("empty", folder: true)])
        let model = ArchiveModel(reader: reader, undoManager: nil)
        let paths = model.undamagedPathsToExtract(["docs", nfc, nfd, "empty", "gone.txt"])
        #expect(paths.map { Array($0.unicodeScalars) }.sorted { $0.count < $1.count }
                == [Array("empty".unicodeScalars), Array(nfc.unicodeScalars)])

        let tested = TestedArchiveModel(model)
        #expect(tested.isCurrent(model))
        #expect(!tested.isCurrent(nil))
        #expect(!tested.isCurrent(ArchiveModel(reader: reader, undoManager: nil)))
        _ = try model.newFolder(in: "")
        #expect(!tested.isCurrent(model))
        let edited = TestedArchiveModel(model)
        model.didSave(reader: reader)
        #expect(!edited.isCurrent(model))
    }
}
