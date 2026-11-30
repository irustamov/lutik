import Foundation
import Testing
@testable import Kernir

/// #6 S2: the nested archive's own copy (`NestedArchiveCopy`). Each test works in a fresh folder of
/// its own as the "temporary directory", so the launch sweep never touches another run's copies.
struct NestedArchiveCopyTests {
    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("NestedCopyTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// The copy is `<tmp>/Kernir-Nested-<UUID>/<entry name>`, and outlives the extracted file it came
    /// from (the parent reader's temporary file goes with the parent's reader).
    @Test func copyLivesInItsOwnFolderAndOutlivesTheSource() async throws {
        let tmp = try makeFolder()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let source = tmp.appendingPathComponent("extracted-by-reader.bin")
        let bytes = Data("PK inner".utf8)
        try bytes.write(to: source)

        let copy = try await NestedArchiveCopy.make(from: source, name: "inner.zip", in: tmp)
        try FileManager.default.removeItem(at: source)

        #expect(copy.lastPathComponent == "inner.zip")
        #expect(copy.deletingLastPathComponent().lastPathComponent.hasPrefix("Kernir-Nested-"))
        #expect(copy.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL
            == tmp.standardizedFileURL)
        #expect(NestedArchiveCopy.isCopy(copy))
        #expect(try Data(contentsOf: copy) == bytes)
    }

    /// Closing the child removes its whole folder; a URL that isn't a copy is never removed.
    @Test func removeTakesTheFolderAndLeavesOtherFiles() async throws {
        let tmp = try makeFolder()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let source = tmp.appendingPathComponent("a.zip")
        try Data("x".utf8).write(to: source)
        let copy = try await NestedArchiveCopy.make(from: source, name: "a.zip", in: tmp)

        #expect(NestedArchiveCopy.remove(source) == nil)
        await NestedArchiveCopy.remove(copy)?.value
        await NestedArchiveCopy.remove(copy)?.value // already gone: nothing

        #expect(FileManager.default.fileExists(atPath: source.path))
        #expect(!FileManager.default.fileExists(atPath: copy.deletingLastPathComponent().path))
    }

    /// A failed copy (no such source) leaves no folder behind.
    @Test func failedCopyLeavesNoFolder() async throws {
        let tmp = try makeFolder()
        defer { try? FileManager.default.removeItem(at: tmp) }
        await #expect(throws: (any Error).self) {
            _ = try await NestedArchiveCopy.make(from: tmp.appendingPathComponent("missing.zip"),
                                                 name: "missing.zip", in: tmp)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: tmp.path).isEmpty)
    }

    /// A cancellation that lands while copying leaves no copy (Cancel on the progress sheet).
    @Test func cancelledCopyLeavesNoFolder() async throws {
        let tmp = try makeFolder()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let source = tmp.appendingPathComponent("b.zip")
        try Data("x".utf8).write(to: source)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await NestedArchiveCopy.make(from: source, name: "b.zip", in: tmp)
        }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(try FileManager.default.contentsOfDirectory(atPath: tmp.path) == ["b.zip"])
    }

    /// The launch sweep removes stale `Kernir-Nested-*` folders only: made before the launch, never
    /// one a nested archive opened since holds, nor anything else.
    @Test func sweepRemovesOnlyNestedFoldersOlderThanLaunch() throws {
        let tmp = try makeFolder()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fileManager = FileManager.default
        let stale = "Kernir-Nested-\(UUID().uuidString)"
        let fresh = "Kernir-Nested-\(UUID().uuidString)"
        for name in [stale, fresh, "Staging", "Shared"] {
            try fileManager.createDirectory(at: tmp.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        try fileManager.setAttributes([.creationDate: Date(timeIntervalSinceNow: -3600)],
                                      ofItemAtPath: tmp.appendingPathComponent(stale).path)
        try Data().write(to: tmp.appendingPathComponent("keep.zip"))

        NestedArchiveCopy.sweep(in: tmp, createdBefore: Date(timeIntervalSinceNow: -60))

        #expect(Set(try fileManager.contentsOfDirectory(atPath: tmp.path)) == [fresh, "Staging", "Shared", "keep.zip"])
    }
}
