import Foundation
import KernirCore

/// One entry of an archive as Shortcuts' List Archive Contents returns it (the intent maps it to
/// `ArchiveItemEntity`).
struct ShortcutArchiveItem: Equatable, Sendable {
    /// The entry's path in the archive, "/"-separated (KernirCore's `ArchiveEntry.path`).
    var path: String
    /// The path's last component (`ArchiveEntry.name`).
    var name: String
    var isFolder: Bool
    /// Uncompressed size in bytes; nil for folders and when the archive doesn't say.
    var size: Int64?
    var modified: Date?
    var isEncrypted: Bool

    init(path: String, name: String, isFolder: Bool, size: Int64?, modified: Date?, isEncrypted: Bool) {
        self.path = path
        self.name = name
        self.isFolder = isFolder
        self.size = size
        self.modified = modified
        self.isEncrypted = isEncrypted
    }

    init(entry: ArchiveEntry) {
        self.init(path: entry.path, name: entry.name, isFolder: entry.isDirectory, size: entry.size,
                  modified: entry.modificationDate, isEncrypted: entry.isEncrypted)
    }
}

extension ShortcutArchiveActions {
    /// The entries of `archive` in the archive's order, without Finder metadata (`isHidden`, as the
    /// app's tree and Extract leave it out). The engine already lists every folder (it makes up the
    /// ones an archive leaves out), so none are added here. Writes nothing.
    /// Passwords as in `extract`: `password` when not empty, else one remembered for this very
    /// path; an archive that can't be listed without one (a 7z with encrypted headers) then throws
    /// `ShortcutActionError.passwordNeeded`, and so does a wrong remembered one. A zip whose files
    /// are encrypted lists with no password or the right one; a wrong one fails to open (a typed
    /// one as `ArchiveError.wrongPassword`, a remembered one asks, as above). Other `ArchiveError`s
    /// pass through. The intent calls `sweep(workspace:)` first; this doesn't.
    static func list(archive: URL, password: String?,
                     workspace: ShortcutWorkspace = ShortcutWorkspace()) async throws -> [ShortcutArchiveItem] {
        let (reader, _) = try await openReader(archive, password: password, workspace: workspace)
        return reader.entries.filter { !isHidden($0.path) }.map(ShortcutArchiveItem.init(entry:))
    }
}
