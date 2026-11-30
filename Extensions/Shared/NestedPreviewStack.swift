import Foundation
import KernirCore
import Observation
import os

/// Caps for opening archives nested inside the previewed one (#6). Crafted nested archives are depth and size bombs;
/// every level is a user click, one at a time, so nothing fans out.
enum NestedPreviewLimits {
    /// Bytes extracted for the whole chain of open levels together, not per level.
    static let maxInnerBytes: Int64 = 512 * 1024 * 1024
    /// Nested levels below the file Quick Look gave us. Rows at the last level don't open.
    static let maxDepth = 3
}

/// Extracts one entry of an archive for the preview.
protocol InnerArchiveExtracting: Sendable {
    /// Writes the entry at `path` (as `PreviewListing` rows identify entries) of `archive` to `destination`, whose
    /// folder already exists. Throws a preview-budget `ArchiveNestingError` past `maxBytes`; honours cancellation.
    func extract(archive: URL, path: String, to destination: URL, maxBytes: Int64) async throws
}

/// The drill-in stack of a Quick Look preview: the root is the file Quick Look gave us; each pushed level is an inner
/// archive the user opened, extracted into a folder of its own that goes away on `back()`, `closeAll()` and deinit.
@MainActor @Observable
final class NestedPreviewStack {
    enum State: Equatable, Sendable {
        case loading
        case loaded(PreviewContent)
        /// An error with no placeholder of its own (the root hands those to Quick Look's generic preview).
        case failed
    }

    struct Level: Identifiable, Equatable, Sendable {
        let id: UUID
        /// The row and owner it was opened from: its value in the iOS NavigationStack's path.
        let route: NestedPreviewRoute
        /// 1 for a level opened from the root, one more per level below. Kept by the level, so a popped level still
        /// knows it (its screen slides out after the pop).
        let depth: Int
        /// The entry's name, for the navigation title.
        let title: String
        let entryPath: String
        /// The level's own temporary folder.
        let folder: URL
        /// The extracted inner archive, inside `folder`.
        let file: URL
        fileprivate(set) var state: State
        /// Size of `file`, counted against the chain's byte budget.
        fileprivate(set) var bytes: Int64 = 0
    }

    /// Parent of the level folders.
    nonisolated static var temporaryRoot: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("KernirQLNested", isDirectory: true)
    }

    /// Level folders older than this are orphans of a killed process (Quick Look kills appexes without deinit).
    nonisolated static let orphanAge: TimeInterval = 60 * 60

    /// Runs once per process, on the first init, off the main actor.
    private static let sweepOnce: Void = {
        _ = Task.detached(priority: .utility) {
            NestedPreviewStack.sweepOrphans(in: NestedPreviewStack.temporaryRoot,
                                            olderThan: NestedPreviewStack.orphanAge)
        }
    }()

    let rootURL: URL
    let rootContent: PreviewContent
    private(set) var levels: [Level] = []
    /// Bumped by `navigate(to:)` when it refuses (part of) a path, so the NavigationStack re-reads the path.
    var pathRevision = 0

    /// nil keeps drill-in off: no row opens.
    private let extractor: (any InnerArchiveExtracting)?
    private let isArchive: @Sendable (ArchiveEntry) -> Bool
    private let byteBudget: Int64
    private let janitor = Janitor()
    /// The level whose extraction task is still running, even if it was popped: one extraction at a time.
    private var inFlight: UUID?

    /// `isArchive` says whether a row's entry opens as a nested archive (by default ws3's rule, the app's too).
    init(rootURL: URL, rootContent: PreviewContent, extractor: (any InnerArchiveExtracting)?,
         isArchive: @escaping @Sendable (ArchiveEntry) -> Bool = { NestedArchive.isArchiveEntry($0) },
         byteBudget: Int64 = NestedPreviewLimits.maxInnerBytes) {
        self.rootURL = rootURL
        self.rootContent = rootContent
        self.extractor = extractor
        self.isArchive = isArchive
        self.byteBudget = byteBudget
        _ = Self.sweepOnce
    }

    deinit {
        janitor.removeAll()
    }

    var isLoading: Bool { levels.contains { $0.state == .loading } }

    /// Whether rows can open at all (an extractor was given).
    var isDrillInEnabled: Bool { extractor != nil }

    /// What the next level may still extract: the budget minus the files of the open levels.
    var remainingBytes: Int64 { byteBudget - levels.reduce(0) { $0 + $1.bytes } }

    /// The level on top, whose rows alone can open; nil for the root (no level open).
    var topLevelID: Level.ID? { levels.last?.id }

    /// Whether `row`, a row of the level `owner` (nil for the root), opens. Only rows of the top level do: a hidden
    /// parent's table may still get a key press, and its row would be extracted from the wrong archive.
    func canOpen(_ row: ArchiveNode, from owner: Level.ID?) -> Bool {
        owner == topLevelID && !isBusy && opens(row, from: owner)
    }

    /// Whether `row`, a row of the level `owner` (nil for the root), is an archive that opens from there at all:
    /// drill-in is on, it is an archive file and `owner` is above the depth cap. Unlike `canOpen`, true while
    /// something loads and for levels below the top one (iOS keeps their links, so the rows don't shift on Back).
    func opens(_ row: ArchiveNode, from owner: Level.ID?) -> Bool {
        let depth: Int
        if let owner {
            guard let index = levels.firstIndex(where: { $0.id == owner }) else { return false }
            depth = index + 1
        } else {
            depth = 0
        }
        return opens(row, atDepth: depth)
    }

    /// Whether `row`, a row of a listing at `depth` (0 for the root), is an archive that opens from that depth,
    /// whether or not that level is still open.
    func opens(_ row: ArchiveNode, atDepth depth: Int) -> Bool {
        guard extractor != nil, !row.entry.isDirectory, isArchive(row.entry) else { return false }
        return depth < NestedPreviewLimits.maxDepth
    }

    /// A level is loading, or a popped level's extraction is still ending: nothing opens until it has.
    var isBusy: Bool { isLoading || inFlight != nil }

    /// Pushes a loading level for `row` (a row of `owner`, nil for the root) and extracts and lists it; nil (and
    /// nothing pushed) when `canOpen` is false. With the byte budget spent, the level shows `.tooLarge` without
    /// extracting (and nil is returned).
    /// The task is returned for tests; `back()` and `closeAll()` cancel it, but nothing opens until it has ended.
    @discardableResult
    func open(_ row: ArchiveNode, from owner: Level.ID?) -> Task<Void, Never>? {
        guard canOpen(row, from: owner), let extractor else { return nil }
        let parent = levels.last?.file ?? rootURL
        let id = UUID()
        let folder = Self.temporaryRoot.appendingPathComponent(id.uuidString, isDirectory: true)
        let file = folder.appendingPathComponent(Self.leafName(for: row.entry.path), isDirectory: false)
        var level = Level(id: id, route: .open(row, from: owner), depth: levels.count + 1, title: row.entry.name, entryPath: row.entry.path,
                          folder: folder, file: file, state: .loading)
        guard remainingBytes > 0 else {
            // The chain's budget is spent: the owner's "Archive too large to preview", nothing extracted.
            level.state = .loaded(.tooLarge)
            levels.append(level)
            return nil
        }
        touchOpenLevels()
        janitor.add(folder)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            level.state = .failed
            levels.append(level)
            return nil
        }
        levels.append(level)

        let path = row.entry.path
        let maxBytes = remainingBytes
        inFlight = id
        let task = Task { [weak self] in
            let (state, bytes) = await Self.extractAndLoad(extractor: extractor, parent: parent, path: path,
                                                           file: file, maxBytes: maxBytes)
            if let self {
                if self.inFlight == id { self.inFlight = nil }
                self.janitor.removeTask(id)
            }
            guard let self, !Task.isCancelled, let index = self.levels.firstIndex(where: { $0.id == id }) else {
                // Popped or closed meanwhile; the extractor may have written after the folder went.
                try? FileManager.default.removeItem(at: folder)
                return
            }
            self.levels[index].state = state
            self.levels[index].bytes = bytes
        }
        janitor.addTask(task, for: id)
        return task
    }

    /// Pops the top level, cancelling its extraction and deleting its folder.
    func back() {
        guard let level = levels.popLast() else { return }
        janitor.cancelTask(for: level.id)
        janitor.remove(level.folder)
        touchOpenLevels()
    }

    /// Pops every level, cancelling any extraction and deleting every level folder.
    func closeAll() {
        levels = []
        janitor.removeAll()
    }

    /// Another process's orphan sweep goes by folder age: keeps the open levels young when the user acts on them
    /// (opening a child, or going back to an idle parent).
    private func touchOpenLevels() {
        for level in levels {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: level.folder.path)
        }
    }

    /// Removes level folders left behind in `root` by processes that were killed: only its direct children, only
    /// real folders named like a level (a UUID; symlinks are skipped, never followed), only those last modified more
    /// than `maxAge` ago. Live levels share the root; the age is what keeps them.
    nonisolated static func sweepOrphans(in root: URL, olderThan maxAge: TimeInterval, now: Date = Date()) {
        let fileManager = FileManager.default
        let keys: [URLResourceKey] = [.isSymbolicLinkKey, .isDirectoryKey, .contentModificationDateKey]
        guard (try? root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
              let children = try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: keys)
        else { return }
        let cutoff = now.addingTimeInterval(-maxAge)
        for child in children where UUID(uuidString: child.lastPathComponent) != nil {
            guard let values = try? child.resourceValues(forKeys: Set(keys)),
                  values.isSymbolicLink == false, values.isDirectory == true,
                  let modified = values.contentModificationDate, modified < cutoff
            else { continue }
            try? fileManager.removeItem(at: child)
        }
    }

    private nonisolated static func extractAndLoad(
        extractor: any InnerArchiveExtracting, parent: URL, path: String, file: URL, maxBytes: Int64
    ) async -> (State, Int64) {
        var failure: (any Error)?
        do {
            try await extractor.extract(archive: parent, path: path, to: file, maxBytes: maxBytes)
        } catch {
            failure = error
        }
        let bytes = regularFileSize(at: file)
        if let failure {
            // The engine deletes `file` when extraction fails, so its format can't be detected from it: pass nil.
            return (PreviewLoader.content(for: failure, at: nil).map(State.loaded) ?? .failed, bytes ?? 0)
        }
        // Only a regular file is an extracted archive, and only its size is counted against the chain's budget: a
        // folder or a link there (whatever put it there) is neither listed nor followed.
        guard let bytes else { return (.failed, 0) }
        guard !Task.isCancelled else { return (.failed, bytes) }
        do {
            return (.loaded(try await PreviewLoader.load(file)), bytes)
        } catch {
            return (.failed, bytes)
        }
    }

    /// The size of the regular file at `url`; nil when nothing is there or it is not a regular file (never follows a
    /// link: `attributesOfItem` describes the link itself).
    nonisolated static func regularFileSize(at url: URL) -> Int64? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular
        else { return nil }
        return (attributes[.size] as? NSNumber)?.int64Value
    }

    /// The file name for an extracted entry: its last path component without NULs, at most 255 UTF-8 bytes, keeping
    /// the extension (format detection needs it, e.g. "a.zip" out of a.zip.gz). Never "", "." or "..": those fall
    /// back to "archive" (plus the extension, when a name was too long to keep).
    nonisolated static func leafName(for entryPath: String) -> String {
        let maxBytes = 255
        let fallback = "archive"
        var scalars = String.UnicodeScalarView(
            entryPath.unicodeScalars.split(separator: "/", omittingEmptySubsequences: true).last ?? [])
        scalars.removeAll { $0 == "\u{0}" }
        let leaf = String(scalars)
        if leaf.isEmpty || leaf == "." || leaf == ".." { return fallback }
        if leaf.utf8.count <= maxBytes { return leaf }

        let ext = (leaf as NSString).pathExtension
        let suffix = ext.isEmpty ? "" : "." + ext
        guard suffix.utf8.count < maxBytes else { return fallback }
        let stem = String(String.UnicodeScalarView(leaf.unicodeScalars.dropLast(suffix.unicodeScalars.count)))
        var kept = ""
        var used = suffix.utf8.count
        for character in stem {
            used += character.utf8.count
            if used > maxBytes { break }
            kept.append(character)
        }
        if kept.isEmpty || kept == "." {
            return fallback.utf8.count + suffix.utf8.count <= maxBytes ? fallback + suffix : fallback
        }
        return kept + suffix
    }
}

/// The level folders and every live extraction task (by level id), reachable from the nonisolated deinit.
private final class Janitor: Sendable {
    private struct Contents: Sendable {
        var folders: [URL] = []
        var tasks: [UUID: Task<Void, Never>] = [:]
    }

    private let contents = OSAllocatedUnfairLock(initialState: Contents())

    func add(_ folder: URL) {
        contents.withLock { $0.folders.append(folder) }
    }

    func addTask(_ task: Task<Void, Never>, for id: UUID) {
        contents.withLock { $0.tasks[id] = task }
    }

    func removeTask(_ id: UUID) {
        contents.withLock { _ = $0.tasks.removeValue(forKey: id) }
    }

    func cancelTask(for id: UUID) {
        contents.withLock { $0.tasks[id] }?.cancel()
    }

    func remove(_ folder: URL) {
        contents.withLock { $0.folders.removeAll { $0 == folder } }
        try? FileManager.default.removeItem(at: folder)
    }

    func removeAll() {
        let (folders, tasks) = contents.withLock { contents in
            defer { contents = Contents() }
            return (contents.folders, Array(contents.tasks.values))
        }
        for task in tasks { task.cancel() }
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
    }
}
