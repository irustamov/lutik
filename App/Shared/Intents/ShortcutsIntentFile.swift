import AppIntents
import Foundation
import KernirCore

/// A Shortcuts file as a local URL for the time of one action.
enum ShortcutsIntentFile {
    /// Runs `body` with `file`'s URL: its `fileURL` in place (inside a security-scoped access window
    /// when it needs one), else (no URL, or one that can't be read) its data written to
    /// `<root>/in/<uuid>/<filename>`, locked while `body` runs and removed afterwards. A URL that can't be read with no data
    /// throws `ArchiveError.io` (naming the file only) instead of passing on an empty file.
    static func withLocalURL<T: Sendable>(of file: IntentFile, in root: URL,
                                          _ body: (URL) async throws -> T) async throws -> T {
        let local = try LocalFile(file, in: root)
        defer { local.end() }
        return try await body(local.url)
    }

    /// `withLocalURL` for several files at once (Create Archive's inputs), in the given order: each
    /// by its URL in place, or its data in a `<root>/in/<uuid>/<filename>` of its own (two data files
    /// with one filename don't collide here; Create Archive names such inputs apart inside the
    /// archive, `ShortcutArchiveActions.entryNames`). All stay readable while `body` runs and are let go of (copies
    /// removed) afterwards, by a throw or a cancel too; a file that fails to come in ends the ones
    /// before it the same way.
    static func withLocalURLs<T: Sendable>(of files: [IntentFile], in root: URL,
                                           _ body: ([URL]) async throws -> T) async throws -> T {
        var locals: [LocalFile] = []
        defer { for local in locals.reversed() { local.end() } }
        for file in files { locals.append(try LocalFile(file, in: root)) }
        return try await body(locals.map(\.url))
    }

    /// One Shortcuts file made local: its URL, and `end()` to stop its access window or remove its copy.
    private final class LocalFile {
        let url: URL
        private let isScoped: Bool
        private let copyFolder: URL?
        private let lock: OpenedFolderLock?

        init(_ file: IntentFile, in root: URL) throws {
            // Set when the URL can't be read: the data is read inside its access window, before the stop.
            var urlFallbackData: Data?
            if let url = file.fileURL {
                let isScoped = url.startAccessingSecurityScopedResource()
                // Readable inside the access window, not just "access started": iOS starts a window
                // (returns true) for a URL in the app's container even when nothing is there.
                if FileManager.default.isReadableFile(atPath: url.path) {
                    self.url = url
                    self.isScoped = isScoped
                    copyFolder = nil
                    lock = nil
                    return
                }
                ShortcutArchiveActions.logRunProblem("Shortcuts file URL not readable; using its data")
                urlFallbackData = file.data
                if isScoped { url.stopAccessingSecurityScopedResource() }
            }
            let lastComponent = (file.filename as NSString).lastPathComponent
            let name = lastComponent.isEmpty || lastComponent == "." || lastComponent == ".." ? "archive" : lastComponent
            // `data` loads the whole file into memory (Shortcuts gives no stream); only for files
            // that come without a readable URL.
            let data = urlFallbackData ?? file.data
            if data.isEmpty, file.fileURL != nil {
                throw ArchiveError.io(String(localized: "Shortcuts passed “\(name)” without its contents.", table: "Intents",
                                             comment: "Detail of a Shortcuts action's error: the archive file it was given can't be read and came with no data. The placeholder is the file name."))
            }
            let folder = root.appendingPathComponent(ShortcutWorkspace.inboxName, isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            // Locked while the action uses it: the sweep (`ShortcutArchiveActions.sweep`) leaves a locked
            // input whatever its age. Removed by `end()`.
            let lock = OpenedFolderLock(folder)
            if lock == nil { ShortcutArchiveActions.logRunProblem("Cannot lock a Shortcuts input folder; the action goes on unlocked") }
            let url = folder.appendingPathComponent(name)
            do {
                try data.write(to: url, options: .withoutOverwriting)
            } catch {
                try? FileManager.default.removeItem(at: folder)
                withExtendedLifetime(lock) {}
                throw error
            }
            self.url = url
            isScoped = false
            copyFolder = folder
            self.lock = lock
        }

        /// Stops the access window, or removes the copy (then lets go of its lock).
        func end() {
            if isScoped { url.stopAccessingSecurityScopedResource() }
            if let copyFolder { try? FileManager.default.removeItem(at: copyFolder) }
            withExtendedLifetime(lock) {}
        }
    }
}
