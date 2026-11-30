import Foundation
import os

/// The file a nested archive opens from (#6): the entry the parent's reader extracted, copied
/// (`copyItem`, an APFS clone) into a folder of its own in the temporary directory,
/// `Kernir-Nested-<UUID>/<entry name>`. The copy never points into the parent reader's cache,
/// so it outlives the parent's reader and document. The nested document owns the folder and
/// removes it when it closes (`remove`); a crash leaves it to the next launch's `sweep`.
enum NestedArchiveCopy {
    /// Every copy folder's name starts with this.
    static let folderPrefix = "Kernir-Nested-"

    private static let logger = Logger(subsystem: "com.kernir.app", category: "nested")

    /// Copies `source` (an extracted entry) to `<directory>/Kernir-Nested-<UUID>/<name>` and returns
    /// the copy. Off the main thread. A failure (disk full: `.io`/`fileWriteOutOfSpace`) leaves no
    /// folder behind; so does a cancellation that arrives during the copy.
    static func make(from source: URL, name: String,
                     in directory: URL = FileManager.default.temporaryDirectory) async throws -> URL {
        let folder = directory.appendingPathComponent(folderPrefix + UUID().uuidString, isDirectory: true)
        // A name with a slash would leave the folder: only its last component is used.
        let fileName = (name as NSString).lastPathComponent
        let copy = folder.appendingPathComponent(fileName.isEmpty ? source.lastPathComponent : fileName)
        do {
            try await Task.detached(priority: Task.currentPriority) {
                let fileManager = FileManager.default
                try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
                try fileManager.copyItem(at: source, to: copy)
            }.value
            try Task.checkCancellation()
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        return copy
    }

    /// Whether `url` is a copy made by `make`: its folder is a `Kernir-Nested-` one.
    static func isCopy(_ url: URL) -> Bool {
        url.deletingLastPathComponent().lastPathComponent.hasPrefix(folderPrefix)
    }

    /// Removes the folder holding `copy`, off the main thread (a copy may be gigabytes); the task
    /// returned ends once it is gone. Nothing for a URL that isn't a copy (`isCopy`), so a user's own
    /// file is never touched, nor for one already gone.
    @discardableResult
    static func remove(_ copy: URL) -> Task<Void, Never>? {
        guard isCopy(copy) else { return nil }
        let folder = copy.deletingLastPathComponent()
        return Task.detached(priority: .utility) {
            do {
                try FileManager.default.removeItem(at: folder)
            } catch CocoaError.fileNoSuchFile {
                return
            } catch {
                logger.error("Cannot remove a nested archive's copy: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// At launch: removes every `Kernir-Nested-*` folder left in `directory` (a crash, or a kill
    /// while a nested archive was open) made before `date`, the launch: a nested archive opened
    /// since keeps its copy. Nothing else in the folder is touched.
    static func sweep(in directory: URL = FileManager.default.temporaryDirectory, createdBefore date: Date) {
        let fileManager = FileManager.default
        guard let names = try? fileManager.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names where name.hasPrefix(folderPrefix) {
            let folder = directory.appendingPathComponent(name, isDirectory: true)
            guard let created = try? folder.resourceValues(forKeys: [.creationDateKey]).creationDate,
                  created < date else { continue }
            try? fileManager.removeItem(at: folder)
        }
    }
}
