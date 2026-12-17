import Foundation
import Testing
import KernirCore
@testable import Kernir

/// Shortcuts' Test Archive core (`ShortcutArchiveActions.test`): Is Intact and the report as the
/// app's Copy Report words it (`ArchiveTestSummary`), Extract's password rules, cancellation, and
/// nothing written. Every test works in a temporary root of its own.
struct ShortcutTestTests {
    private static var manifest: ShortcutArchiveActionsTests.Manifest { ShortcutArchiveActionsTests.manifest }

    /// A workspace in a fresh root (never created by `test`); no remembered passwords.
    private static func workspace() -> ShortcutWorkspace {
        var workspace = ShortcutWorkspace()
        workspace.root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShortcutTest-\(UUID().uuidString)", isDirectory: true)
        workspace.rememberedPassword = { _ in nil }
        return workspace
    }

    /// Runs `body` with a copy of the fixture and a fresh workspace, then removes both.
    private static func withFixture<T>(_ file: String, _ body: (URL, ShortcutWorkspace) async throws -> T)
        async throws -> T {
        let archive = try Fixture.copy(file)
        let workspace = workspace()
        defer {
            try? FileManager.default.removeItem(at: archive.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: workspace.root)
        }
        return try await body(archive, workspace)
    }

    /// What the app's Test Archive says about the same file: the expected headline and report.
    private static func summary(_ archive: URL) async throws -> ArchiveTestSummary {
        let reader = try await Archive.open(at: archive, password: nil)
        return ArchiveTestSummary(report: try await reader.test(progress: nil), archiveName: archive.lastPathComponent,
                                  format: reader.format)
    }

    // MARK: Results

    /// The spec's acceptance: a zip with a bad CRC is not intact, and the report names the damaged
    /// entry with its reason, under the damaged headline. Nothing is written.
    @Test(.enabled(if: Fixture.isReadable))
    func badCRCIsNotIntact() async throws {
        try await Self.withFixture("corrupt/bad-crc.zip") { archive, workspace in
            let result = try await ShortcutArchiveActions.test(archive: archive, password: nil, progress: nil,
                                                               workspace: workspace)
            #expect(!result.isIntact)
            #expect(result.report.contains("docs/notes.txt"))
            let expected = try await Self.summary(archive)
            #expect(result.headline == expected.title)
            #expect(result.report == expected.reportText)
            #expect(result.report.hasPrefix(result.headline + "\n"))
            let row = try #require(expected.rows.first)
            #expect(row.path == "docs/notes.txt")
            #expect(result.report.contains(row.reason))
            #expect(!FileManager.default.fileExists(atPath: workspace.root.path), "test writes nothing")
        }
    }

    /// Clean fixtures are intact, under the no-problems headline.
    @Test(.enabled(if: Fixture.isReadable), arguments: ["zip/deflate.zip", "7z/lzma2.7z", "7z/unicode.7z"])
    func cleanFixtureIsIntact(_ file: String) async throws {
        try await Self.withFixture(file) { archive, workspace in
            let result = try await ShortcutArchiveActions.test(archive: archive, password: nil, progress: nil,
                                                               workspace: workspace)
            #expect(result.isIntact, "\(file): \(result.report)")
            let expected = try await Self.summary(archive)
            #expect(expected.isClean)
            #expect(result.headline == expected.title)
            #expect(result.report == expected.reportText)
            #expect(result.report.contains(archive.lastPathComponent))
            #expect(!FileManager.default.fileExists(atPath: workspace.root.path), "test writes nothing")
        }
    }

    // MARK: Passwords

    /// Encrypted archives without a password ask for one, wherever the engine notices: when opening
    /// (7z, encrypted headers), when testing throws (zip) or in the report's rows (7z, encrypted data).
    @Test(.enabled(if: Fixture.isReadable),
          arguments: ["7z/encrypted-headers.7z", "zip/aes256.zip", "7z/encrypted-data.7z", "zip/mixed-encryption.zip"])
    func encryptedWithoutAPasswordNeedsOne(_ file: String) async throws {
        try await Self.withFixture(file) { archive, workspace in
            for typed in [nil, ""] as [String?] {
                await #expect(throws: ShortcutActionError.passwordNeeded, "\(file)") {
                    try await ShortcutArchiveActions.test(archive: archive, password: typed, progress: nil,
                                                          workspace: workspace)
                }
            }
        }
    }

    /// A typed wrong password is the archive's own error, as in Extract; a wrong remembered one (none
    /// typed) asks instead. With these real fixtures the 7z cases get `.wrongPassword` from `open`,
    /// so they go through `openReader`'s mapping, not the report's rows; the rows path (every row a
    /// wrong password, none read) is covered by `passwordRowsInTheReport`.
    @Test(.enabled(if: Fixture.isReadable), arguments: ["7z/encrypted-headers.7z", "zip/aes256.zip", "7z/encrypted-data.7z"])
    func wrongPassword(_ file: String) async throws {
        try await Self.withFixture(file) { archive, workspace in
            let wrong = Self.manifest.wrongPassword
            await #expect(throws: ArchiveError.wrongPassword, "\(file)") {
                try await ShortcutArchiveActions.test(archive: archive, password: wrong, progress: nil,
                                                      workspace: workspace)
            }
            var remembering = workspace
            remembering.rememberedPassword = { _ in wrong }
            for typed in [nil, ""] as [String?] {
                await #expect(throws: ShortcutActionError.passwordNeeded, "\(file)") {
                    try await ShortcutArchiveActions.test(archive: archive, password: typed, progress: nil,
                                                          workspace: remembering)
                }
            }
        }
    }

    /// The right password, typed or remembered for this very path, tests clean.
    @Test(.enabled(if: Fixture.isReadable), arguments: ["7z/encrypted-headers.7z", "zip/aes256.zip", "7z/encrypted-data.7z"])
    func rightPasswordIsIntact(_ file: String) async throws {
        try await Self.withFixture(file) { archive, workspace in
            let password = Self.manifest.password
            let typed = try await ShortcutArchiveActions.test(archive: archive, password: password, progress: nil,
                                                              workspace: workspace)
            #expect(typed.isIntact, "\(file): \(typed.report)")
            var remembering = workspace
            let expected = archive.standardizedFileURL.path
            remembering.rememberedPassword = { $0.path == expected ? password : nil }
            let remembered = try await ShortcutArchiveActions.test(archive: archive, password: nil, progress: nil,
                                                                   workspace: remembering)
            #expect(remembered.isIntact, "\(file): \(remembered.report)")
            #expect(!FileManager.default.fileExists(atPath: workspace.root.path), "test writes nothing")
        }
    }

    // MARK: Reports from the engine

    /// A reader whose `test` gives `result`.
    private struct ReportReader: ArchiveReading {
        let url: URL
        let result: @Sendable () async throws -> ArchiveTestReport
        var format: ArchiveFormat { .zip }
        var entries: [ArchiveEntry] {
            [ArchiveEntry(path: "a.txt", isDirectory: false, size: 1, compressedSize: 1, modificationDate: nil),
             ArchiveEntry(path: "b.txt", isDirectory: false, size: 1, compressedSize: 1, modificationDate: nil)]
        }
        var isEncrypted: Bool { true }
        func extract(_ paths: [String]?, to directory: URL, progress: ArchiveProgressHandler?) async throws {
            throw ArchiveError.notImplemented
        }
        func extractToTemporaryFile(_ path: String) async throws -> URL { throw ArchiveError.notImplemented }
        func test(progress: ArchiveProgressHandler?) async throws -> ArchiveTestReport { try await result() }
    }

    private static func run(_ result: @escaping @Sendable () async throws -> ArchiveTestReport,
                            password: String?, remembered: String? = nil) async throws -> ShortcutTestResult {
        var workspace = Self.workspace()
        workspace.rememberedPassword = { _ in remembered }
        workspace.open = { url, _ in ReportReader(url: url, result: result) }
        return try await ShortcutArchiveActions.test(archive: URL(fileURLWithPath: "/nonexistent/x.zip"),
                                                     password: password, progress: nil, workspace: workspace)
    }

    private static func failure(_ path: String, _ error: ArchiveError) -> ArchiveTestFailure {
        ArchiveTestFailure(path: path, error: error, sameBlockPaths: [])
    }

    /// Password rows: a missing password asks (none given), a typed one that read nothing is the
    /// archive's wrong password, one that read some entries keeps the report (zip entries may use
    /// different passwords), not intact.
    @Test func passwordRowsInTheReport() async throws {
        let missing = ArchiveTestReport(checkedCount: 1, failures: [Self.failure("b.txt", .passwordRequired)],
                                        notChecked: [], coverage: .dataChecksums)
        await #expect(throws: ShortcutActionError.passwordNeeded) {
            try await Self.run({ missing }, password: nil)
        }
        let wrongOnly = ArchiveTestReport(checkedCount: 0, failures: [Self.failure("a.txt", .wrongPassword),
                                                                      Self.failure("b.txt", .wrongPassword)],
                                          notChecked: [], coverage: .dataChecksums)
        await #expect(throws: ArchiveError.wrongPassword) {
            try await Self.run({ wrongOnly }, password: "typed")
        }
        await #expect(throws: ShortcutActionError.passwordNeeded) {
            try await Self.run({ wrongOnly }, password: nil, remembered: "remembered")
        }
        let partly = ArchiveTestReport(checkedCount: 1, failures: [Self.failure("b.txt", .wrongPassword)],
                                       notChecked: [], coverage: .dataChecksums)
        let result = try await Self.run({ partly }, password: "typed")
        #expect(!result.isIntact)
        #expect(result.report.contains("b.txt"))
    }

    /// Damage and entries never reached are named in the report, each on a line of its own.
    @Test func reportNamesDamagedAndUncheckedPaths() async throws {
        let report = ArchiveTestReport(checkedCount: 1,
                                       failures: [ArchiveTestFailure(path: "docs/a.txt", error: .corrupted("CRC error"),
                                                                     sameBlockPaths: ["docs/b.txt"])],
                                       notChecked: ["docs/c.txt"], coverage: .dataChecksums)
        let result = try await Self.run({ report }, password: nil)
        #expect(!result.isIntact)
        let expected = ArchiveTestSummary(report: report, archiveName: "x.zip", format: .zip)
        #expect(result.headline == expected.title)
        #expect(result.report == expected.reportText)
        let lines = result.report.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        #expect(lines.contains { $0.hasPrefix("docs/a.txt") })
        #expect(lines.contains("docs/b.txt"))
        #expect(lines.contains("docs/c.txt"))
    }

    /// A cancel while testing passes through: the engine's own, and a task cancelled during the test
    /// whose reader still returned a report (in a task of its own, so this test's task isn't cancelled).
    @Test func cancelPassesThrough() async throws {
        await #expect(throws: ArchiveError.cancelled) {
            try await Self.run({ throw ArchiveError.cancelled }, password: nil)
        }
        let clean = ArchiveTestReport(checkedCount: 2, failures: [], notChecked: [], coverage: .dataChecksums)
        let task = Task {
            try await Self.run({
                _ = withUnsafeCurrentTask { $0?.cancel() }
                return clean
            }, password: nil)
        }
        let outcome = await task.result
        #expect(throws: CancellationError.self) { try outcome.get() }
    }
}
