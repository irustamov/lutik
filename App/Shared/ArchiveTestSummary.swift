import Foundation
import KernirCore

/// What Test Archive shows (Mac alert/result sheet, iOS alert/damage list) and copies (Copy Report), built
/// from an `ArchiveTestReport`. Pure value: no UI, no I/O.
///
/// Wording: only data errors (`.corrupted`, `.io`, anything unexpected) count as damage. An entry that needs a
/// password, has the wrong one or uses an encryption the engine can't decrypt is listed with its reason but
/// never called damaged (the report's own rule for `.passwordRequired`).
struct ArchiveTestSummary: Equatable, Sendable {
    /// One failing entry of the report, in report order.
    struct FailureRow: Equatable, Sendable, Identifiable {
        /// The row's index in `rows`: unique even when a report names the same path twice.
        let id: Int
        let path: String
        let reason: String
        /// The other entries of the same solid block/stream, unreadable because of this failure.
        let sameBlockPaths: [String]
        /// "and 2 more in the same block"; nil when `sameBlockPaths` is empty.
        let sameBlockNote: String?
    }

    let archiveName: String
    let isClean: Bool
    /// "No problems found in “x.zip”", "“x.zip” is damaged" or "Some items in “x.zip” couldn't be checked".
    let title: String
    /// "12 items read without errors."
    let checkedLine: String
    /// "3 items are damaged." (failing entries plus their same-block entries); nil when none.
    let damagedLine: String?
    /// "1 item couldn't be decrypted." (password missing or wrong, encryption not supported); nil when none.
    let undecryptableLine: String?
    /// "Not checked: 2 items"; nil when every entry was reached.
    let notCheckedLine: String?
    let notChecked: [String]
    let rows: [FailureRow]
    /// What the test could vouch for, e.g. "TAR stores no checksums for file contents. … checked that every
    /// item can be read."
    let coverageLine: String
    /// `report.affectedPaths`: everything "Extract Undamaged Items…" must leave out.
    let affectedPaths: Set<String>

    /// - Parameters:
    ///   - archiveName: the display name of the tested archive ("x.zip").
    ///   - format: the archive's format, named in the coverage line.
    ///   - appName: the app's user-visible name, named in the coverage line.
    init(report: ArchiveTestReport, archiveName: String, format: ArchiveFormat,
         appName: String = AppDisplayName.current) {
        self.archiveName = archiveName
        isClean = report.isClean
        affectedPaths = report.affectedPaths
        notChecked = report.notChecked
        rows = report.failures.enumerated().map { index, failure in
            FailureRow(id: index, path: failure.path, reason: Self.reason(for: failure.error),
                       sameBlockPaths: failure.sameBlockPaths,
                       sameBlockNote: failure.sameBlockPaths.isEmpty ? nil
                           : String(localized: "and \(failure.sameBlockPaths.count) more in the same block",
                                    table: "Shared"))
        }

        var damaged = Set<String>()
        var undecryptable = Set<String>()
        for failure in report.failures {
            if Self.isEncryptionFailure(failure.error) {
                undecryptable.insert(failure.path)
                undecryptable.formUnion(failure.sameBlockPaths)
            } else {
                damaged.insert(failure.path)
                damaged.formUnion(failure.sameBlockPaths)
            }
        }
        undecryptable.subtract(damaged)

        if report.isClean {
            title = String(localized: "No problems found in “\(archiveName)”", table: "Shared")
        } else if !damaged.isEmpty {
            title = String(localized: "“\(archiveName)” is damaged", table: "Shared")
        } else {
            title = String(localized: "Some items in “\(archiveName)” couldn’t be checked", table: "Shared")
        }
        checkedLine = String(localized: "\(report.checkedCount) items read without errors.", table: "Shared")
        damagedLine = damaged.isEmpty ? nil
            : String(localized: "\(damaged.count) items are damaged.", table: "Shared")
        undecryptableLine = undecryptable.isEmpty ? nil
            : String(localized: "\(undecryptable.count) items couldn’t be decrypted.", table: "Shared")
        notCheckedLine = report.notChecked.isEmpty ? nil
            : String(localized: "Not checked: \(report.notChecked.count) items", table: "Shared")
        coverageLine = Self.coverageLine(report.coverage, format: format, archiveName: archiveName,
                                         appName: appName)
    }

    /// The short reason shown next to a failing entry's path.
    static func reason(for error: ArchiveError) -> String {
        switch error {
        case .corrupted(let detail):
            isChecksumMismatch(detail)
                ? String(localized: "Checksum doesn’t match", table: "Shared")
                : String(localized: "Data is damaged or incomplete", table: "Shared")
        case .wrongPassword:
            String(localized: "Wrong password for this item", table: "Shared")
        case .passwordRequired:
            String(localized: "A password is required for this item", table: "Shared")
        case .unsupportedEncryption:
            String(localized: "Encryption not supported", table: "Shared")
        case .unsupportedFormat, .readOnlyFormat, .entryNotFound, .io, .cancelled, .notImplemented:
            String(localized: "The item couldn’t be read", table: "Shared")
        }
    }

    /// libarchive's own messages: "ZIP bad CRC: …", "CRC error", "File CRC error", zip AES "Authentication
    /// code mismatch", "… checksum …". Anything else is reported as damaged or incomplete data.
    private static func isChecksumMismatch(_ detail: String) -> Bool {
        let text = detail.lowercased()
        return ["crc", "checksum", "authentication code"].contains { text.contains($0) }
    }

    private static func isEncryptionFailure(_ error: ArchiveError) -> Bool {
        switch error {
        case .passwordRequired, .wrongPassword, .unsupportedEncryption: true
        default: false
        }
    }

    static func coverageLine(_ coverage: ArchiveIntegrityCoverage, format: ArchiveFormat, archiveName: String,
                             appName: String) -> String {
        switch coverage {
        case .dataChecksums:
            String(localized: "\(appName) checked every item against the checksums stored in the archive.",
                   table: "Shared")
        case .headersOnly where isTAR(format):
            // Names only the TAR layer; the outer compression may or may not carry its own checksum.
            String(localized: "\(ArchiveFormat.tar.displayName) stores no checksums for file contents. \(appName) checked that every item can be read.",
                   table: "Shared")
        case .headersOnly:
            // About this file only: a format such as XZ or ZST can carry a checksum, this archive has none.
            String(localized: "“\(archiveName)” has no checksums for file contents. \(appName) checked that every item can be read.",
                   table: "Shared")
        case .none:
            String(localized: "\(format.displayName) stores no checksums. \(appName) checked that every item can be read.",
                   table: "Shared")
        }
    }

    private static func isTAR(_ format: ArchiveFormat) -> Bool {
        switch format {
        case .tar, .tarGzip, .tarBzip2, .tarXz, .tarZstd: true
        default: false
        }
    }

    /// The Copy Report text: title, counts, each failure (path, reason, same-block paths), the not-checked
    /// paths and the coverage line. Paths are indented by four spaces under their heading line.
    var reportText: String {
        var lines = [title, ""]
        lines.append(checkedLine)
        if let damagedLine { lines.append(damagedLine) }
        if let undecryptableLine { lines.append(undecryptableLine) }
        if !rows.isEmpty {
            lines.append("")
            for row in rows {
                lines.append(String(localized: "\(row.path): \(row.reason)", table: "Shared"))
                if let note = row.sameBlockNote {
                    lines.append("    " + String(localized: "\(note):", table: "Shared"))
                    lines += row.sameBlockPaths.map { "        " + $0 }
                }
            }
        }
        if let notCheckedLine {
            lines.append("")
            lines.append(notCheckedLine)
            lines += notChecked.map { "    " + $0 }
        }
        lines.append("")
        lines.append(coverageLine)
        return lines.joined(separator: "\n")
    }

    /// The paths to hand to `extract(paths:)` for "Extract Undamaged Items…", in `allEntries` order: every
    /// entry outside `affectedPaths` that has no entry and no affected path below it. Never an entry with
    /// anything below it, whatever its kind: `extract` selects every descendant of a given path (a crafted
    /// listing can keep a file or symlink "a" next to "a/b"), which could pull in a damaged item. Non-empty
    /// folders still come out as the parents of the files extracted into them.
    ///
    /// Every comparison uses `normalizedKey`, the form `extract` itself selects by, so "./a", "/a" or "a/" can't
    /// slip past a damaged "a/b". Entries are returned as spelled; one that normalizes to nothing is left out.
    ///
    /// - Parameter allEntries: the full, unfiltered listing of the same on-disk archive file that was tested
    ///   (not an edited in-memory listing): an entry missing here is never offered, and an entry added since
    ///   the test was never checked.
    func undamagedExtractionPaths(allEntries: [ArchiveEntry]) -> [String] {
        let keyed = allEntries.map { (path: $0.path, key: Self.normalizedKey($0.path)) }
        let affected = Set(affectedPaths.map { Self.normalizedKey($0) ?? $0 })
        var parents = Set<String>()  // every key that has some entry (or affected path) below it
        for key in keyed.compactMap(\.key) + Array(affected) {
            parents.formUnion(Self.ancestors(ofKey: key))
        }
        return keyed.compactMap { entry in
            guard let key = entry.key, !affected.contains(key), !parents.contains(key) else { return nil }
            return entry.path
        }
    }

    /// "a/b/c" gives ["a", "a/b"]: the prefixes before each "/" scalar of a normalized key.
    private static func ancestors(ofKey key: String) -> [String] {
        let scalars = Array(key.unicodeScalars)
        return scalars.indices.filter { scalars[$0] == "/" }
            .map { String(String.UnicodeScalarView(scalars[..<$0])) }
    }

    /// Mirrors KernirCore's internal `EntryPath.normalize`, which `extract(paths:)` applies to every given path:
    /// NUL scalars removed, NFC (unless a run of more than 30 combining marks, which normalize leaves alone),
    /// split on the "/" scalar, empty, "." and ".." parts dropped. nil when nothing remains.
    private static func normalizedKey(_ path: String) -> String? {
        var clean = path
        if path.unicodeScalars.contains(where: { $0.value == 0 }) {
            clean = String(String.UnicodeScalarView(path.unicodeScalars.filter { $0.value != 0 }))
        }
        if !clean.utf8.allSatisfy({ $0 < 0x80 }), !exceedsCombiningRun(clean) {
            clean = clean.precomposedStringWithCanonicalMapping
        }
        let parts = clean.unicodeScalars.split(separator: "/").filter {
            !$0.elementsEqual(["."]) && !$0.elementsEqual([".", "."])
        }
        guard !parts.isEmpty else { return nil }
        var joined = String.UnicodeScalarView()
        for (index, part) in parts.enumerated() {
            if index > 0 { joined.append("/") }
            joined.append(contentsOf: part)
        }
        return String(joined)
    }

    /// EntryPath's guard: more than 30 combining marks (category M or a nonzero combining class) in a row.
    private static func exceedsCombiningRun(_ s: String) -> Bool {
        var run = 0
        for scalar in s.unicodeScalars {
            run = isCombining(scalar) ? run + 1 : 0
            if run > 30 { return true }
        }
        return false
    }

    private static func isCombining(_ scalar: Unicode.Scalar) -> Bool {
        guard scalar.value >= 0x300 else { return false }
        let properties = scalar.properties
        switch properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark: return true
        default: return properties.canonicalCombiningClass != .notReordered
        }
    }
}
