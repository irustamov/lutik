import AppIntents
import Foundation
import Testing
import KernirCore
@testable import Kernir

/// Shortcuts' Test Archive intent: an `IntentFile` in, an Archive Test Result out. Not in the shared
/// harness (AppIntents needs the app target).
struct TestArchiveIntentTests {
    private static func workspace() -> ShortcutWorkspace {
        var workspace = ShortcutWorkspace()
        workspace.root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TestIntent-\(UUID().uuidString)", isDirectory: true)
        workspace.rememberedPassword = { _ in nil }
        workspace.heldRuns = ShortcutHeldRuns()
        return workspace
    }

    /// The entity carries the core's result: Is Intact, the Report, and the headline as its text form.
    @Test(.enabled(if: Fixture.isReadable), arguments: [("corrupt/bad-crc.zip", false), ("zip/deflate.zip", true)])
    func testsByFileURL(_ file: String, _ isIntact: Bool) async throws {
        let archive = try Fixture.copy(file)
        let workspace = Self.workspace()
        defer {
            try? FileManager.default.removeItem(at: archive.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: workspace.root)
        }
        let entity = try await TestArchiveIntent.run(archive: IntentFile(fileURL: archive), password: nil,
                                                     workspace: workspace)
        let result = try await ShortcutArchiveActions.test(archive: archive, password: nil, progress: nil,
                                                           workspace: workspace)
        #expect(entity.isIntact == isIntact)
        #expect(entity.isIntact == result.isIntact)
        #expect(entity.report == result.report)
        #expect(String(localized: entity.displayRepresentation.title) == result.headline)
        if !isIntact { #expect(entity.report.contains("docs/notes.txt")) }
    }

    /// A file that comes as data (no URL) tests the same; its copy in `in` is removed after.
    @Test(.enabled(if: Fixture.isReadable))
    func testsFromData() async throws {
        let archive = try Fixture.copy("corrupt/bad-crc.zip")
        let workspace = Self.workspace()
        defer {
            try? FileManager.default.removeItem(at: archive.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: workspace.root)
        }
        let input = IntentFile(data: try Data(contentsOf: archive), filename: "bad-crc.zip")
        let entity = try await TestArchiveIntent.run(archive: input, password: nil, workspace: workspace)
        #expect(!entity.isIntact)
        #expect(entity.report.contains("docs/notes.txt"))
        #expect(entity.report.contains("bad-crc.zip"))
        let inbox = workspace.root.appendingPathComponent("in", isDirectory: true)
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: inbox.path)) ?? []).isEmpty)
    }

    /// Results are never stored: the query resolves no id, and each result has an id of its own.
    @Test func queryResolvesNoIDs() async throws {
        let result = ShortcutTestResult(isIntact: true, headline: "No problems found in “x.zip”", report: "")
        let first = ArchiveTestResultEntity(result: result), second = ArchiveTestResultEntity(result: result)
        #expect(first.id != second.id)
        let found = try await ArchiveTestResultQuery().entities(for: [first.id])
        #expect(found.isEmpty)
    }

    /// The engine's cancel ends the action as a `CancellationError` (Shortcuts stops without an error).
    @Test func engineCancelIsACancellationError() async throws {
        var workspace = Self.workspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        workspace.open = { _, _ in throw ArchiveError.cancelled }
        await #expect(throws: CancellationError.self) {
            try await TestArchiveIntent.run(archive: IntentFile(data: Data("x".utf8), filename: "x.zip"),
                                            password: nil, workspace: workspace)
        }
    }

    @Test(.enabled(if: Fixture.isReadable), arguments: ["zip/aes256.zip", "7z/encrypted-headers.7z"])
    func runWithoutPasswordNeedsOne(_ file: String) async throws {
        let archive = try Fixture.copy(file)
        let workspace = Self.workspace()
        defer {
            try? FileManager.default.removeItem(at: archive.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: workspace.root)
        }
        await #expect(throws: ShortcutActionError.passwordNeeded) {
            try await TestArchiveIntent.run(archive: IntentFile(fileURL: archive), password: nil, workspace: workspace)
        }
        let entity = try await TestArchiveIntent.run(archive: IntentFile(fileURL: archive),
                                                     password: ShortcutArchiveActionsTests.manifest.password,
                                                     workspace: workspace)
        #expect(entity.isIntact, "\(file): \(entity.report)")
    }

    /// perform() on an encrypted zip with no password asks for one: AppIntents' needs-value error,
    /// neither the archive's error nor the action's own; `run` itself throws the action's own
    /// `passwordNeeded` (what perform maps).
    @Test(.enabled(if: Fixture.isReadable))
    func performWithoutPasswordThrows() async throws {
        let archive = try Fixture.copy("zip/aes256.zip")
        let workspace = Self.workspace()
        defer {
            try? FileManager.default.removeItem(at: archive.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: workspace.root)
        }
        await #expect(throws: ShortcutActionError.passwordNeeded) {
            try await TestArchiveIntent.run(archive: IntentFile(fileURL: archive), password: nil, workspace: workspace)
        }
        var intent = TestArchiveIntent()
        intent.archive = IntentFile(fileURL: archive)
        intent.password = nil
        do {
            _ = try await intent.perform()
            Issue.record("perform succeeded without a password")
        } catch {
            #expect(!(error is ArchiveError) && !(error is ShortcutActionError), "\(type(of: error))")
        }
    }
}
