import Foundation
import os
import KernirCore

/// What a Shortcuts action reports beyond `ArchiveError`. Never carries a password.
enum ShortcutActionError: Error, Equatable, LocalizedError {
    /// The archive needs a password and none was given or remembered for its path: the intent asks for one.
    case passwordNeeded
    /// Create Archive got no files or folders.
    case nothingToArchive

    var errorDescription: String? {
        switch self {
        case .passwordNeeded: ArchiveError.passwordRequired.errorDescription
        case .nothingToArchive:
            String(localized: "There are no files or folders to archive.", table: "Intents",
                   comment: "Error of the Create Archive action in Shortcuts: it was given no files or folders.")
        }
    }
}

/// Where and how the Shortcuts actions work: their temporary folder and the seams tests replace.
struct ShortcutWorkspace: Sendable {
    /// Opens an archive (`Archive.open(at:password:)`).
    typealias Opener = @Sendable (_ url: URL, _ password: String?) async throws -> any ArchiveReading

    /// The folder in `root` that holds inputs which came as data (`<root>/in/<uuid>/<filename>`).
    static let inboxName = "in"
    /// A run works in `<root>/<uuid>/.staging-<uuid>` and removes it when it ends.
    static let stagingPrefix = ".staging-"

    /// Every run's output lives in a fresh `<root>/<uuid>/`; Shortcuts copies it out.
    var root: URL = FileManager.default.temporaryDirectory.appendingPathComponent("Intents", isDirectory: true)
    /// Moves results out of the staging folder (`UniquePlacement`).
    var fileSystem: ExtractionFileSystem = .system
    /// Removes a run's staging, and its folder after a failure or with no results (`ExclusiveCopy.removeItem`:
    /// read-only folders too). The sweep deletes through the folder's lock instead (`OpenedFolderLock.removeFolder`).
    var removeItem: @Sendable (URL) throws -> Void = { try ExclusiveCopy.removeItem(at: $0) }
    /// A remembered password, looked up by the archive's standardized path.
    var rememberedPassword: @Sendable (URL) -> String? = { KeychainPasswordStore.password(for: $0) }
    var open: Opener = { url, password in try await Archive.open(at: url, password: password) }
    /// Run folders in `root` and inputs in `root/in` untouched this long are swept at the start of
    /// every action: Shortcuts copies results out right after the action that made them. A folder
    /// whose lock someone holds (a live run or input, `OpenedFolderLock`) is never swept.
    var maximumAge: TimeInterval = 60 * 60
    /// A run folder that still holds its staging folder may be a live run (its own date stays at
    /// its start while only the staging changes): it is swept only after this long (a crash's
    /// leftovers, whose lock went with the process). Also how long `heldRuns` holds a finished run.
    var maximumUnfinishedAge: TimeInterval = 24 * 60 * 60
    var now: @Sendable () -> Date = { Date() }
    /// The locks this process keeps on its finished runs' folders (tests pass one of their own).
    var heldRuns: ShortcutHeldRuns = .shared
}

/// Locks (`OpenedFolderLock`) on the folders of runs this process finished, so no sweep, this
/// process's or another's, deletes results a shortcut still running here may use later: Shortcuts
/// says nothing when it is done with them. At most `limit` (a descriptor each; the oldest goes
/// first), and `sweep` lets go of those that ended more than `maximumUnfinishedAge` ago. A run let
/// go of is swept by its age again (`maximumAge`); a process's locks go with it.
final class ShortcutHeldRuns: Sendable {
    static let shared = ShortcutHeldRuns()

    private struct Held: Sendable {
        let lock: OpenedFolderLock
        let end: Date
    }

    let limit: Int
    private let held = OSAllocatedUnfairLock<[Held]>(initialState: [])

    init(limit: Int = 32) {
        self.limit = limit
    }

    /// Keeps `lock` (a run's folder, the run ended at `end`), letting go of the oldest past `limit`.
    /// A run let go of this way is open to the sweep once `maximumAge` (1 h) has passed since its end,
    /// so a shortcut that outlives 32 later runs may find its result swept.
    func hold(_ lock: OpenedFolderLock, endedAt end: Date) {
        let limit = limit
        let released = held.withLock { runs -> [Held] in
            runs.append(Held(lock: lock, end: end))
            let excess = max(runs.count - limit, 0)
            defer { runs.removeFirst(excess) }
            return Array(runs.prefix(excess))
        }
        _ = released  // Unlocked here, outside the lock.
    }

    /// Lets go of the runs that ended before `date`.
    func release(endedBefore date: Date) {
        let released = held.withLock { runs -> [Held] in
            let old = runs.filter { run in run.end < date }
            runs.removeAll { run in run.end < date }
            return old
        }
        _ = released
    }

    var count: Int { held.withLock { runs in runs.count } }
}

/// An intent's `Progress` (`ProgressReportingIntent`) filled in by the engine's progress handler:
/// `totalUnitCount` is `unitCount`, `completedUnitCount` the fraction of it. The count never goes
/// back, and fractions outside 0...1 (or not finite) are clamped. `Progress` is thread-safe, and the
/// engine calls the handler from a background thread: hence `@unchecked Sendable`.
final class ShortcutProgress: @unchecked Sendable {
    static let unitCount: Int64 = 1000

    private let progress: Progress
    private let lock = NSLock()

    init(_ progress: Progress) {
        self.progress = progress
        progress.totalUnitCount = Self.unitCount
    }

    /// The engine's handler (`ArchiveProgressHandler`) for this progress.
    var handler: ArchiveProgressHandler {
        { [self] fraction, _ in update(fraction) }
    }

    func update(_ fraction: Double) {
        let clamped = fraction.isFinite ? min(max(fraction, 0), 1) : 0
        let units = Int64((clamped * Double(Self.unitCount)).rounded(.down))
        lock.lock()
        defer { lock.unlock() }
        if units > progress.completedUnitCount { progress.completedUnitCount = units }
    }
}

/// The Shortcuts actions' work, UI-free and without AppIntents (the intents in App/Shared/Intents call it).
enum ShortcutArchiveActions {
    private static let logger = Logger(subsystem: "com.kernir.app", category: "shortcuts")

    /// Logs a run's cleanup problem for the actions in other files: `what` (a fixed text, never a
    /// path or password) and the error's domain and code.
    static func logRunProblem(_ what: String, _ error: (any Error)? = nil) {
        if let error {
            let error = error as NSError
            logger.error("\(what, privacy: .public): \(error.domain, privacy: .public) \(error.code)")
        } else {
            logger.error("\(what, privacy: .public)")
        }
    }

    /// Extracts `archive` (or only the `onlyItems` paths, with what is inside them) into a fresh
    /// `<root>/<uuid>/`. Returns its top-level items sorted by name, or with `onlyItems` the named
    /// items themselves (those that exist, in the given order, each once); folders as directory URLs.
    /// Symlinks are never results: a top-level one, or a named item that is one or lies under one,
    /// is left out (its target may be anywhere, the app's own container included). Symlinks inside a
    /// returned folder stay there as links (never followed here).
    /// Password: `password` when not empty, else one remembered for this very path, else none;
    /// an archive that needs one then throws `ShortcutActionError.passwordNeeded`, and so does a
    /// remembered password that is wrong (Shortcuts asks instead of failing). Other `ArchiveError`s
    /// pass through. Finder metadata (`__MACOSX`, `._` files) is left out unless `onlyItems` names
    /// it. Work happens in `<root>/<uuid>/.staging-<uuid>`; any failure or cancel removes
    /// `<root>/<uuid>` whole. While the staging folder is there, `sweep(workspace:)` leaves the run
    /// alone for `maximumUnfinishedAge`; the run folder is dated when the run ends, so the sweep
    /// counts its age from then. The run folder is locked (`OpenedFolderLock`) from its start, so no
    /// sweep deletes it while the run lives, and the lock is then kept in `workspace.heldRuns`. A run
    /// with no results is removed, not held.
    /// The intents call `sweep(workspace:)` first; this doesn't.
    static func extract(archive: URL, password: String?, onlyItems: [String]?,
                        progress: ArchiveProgressHandler?,
                        workspace: ShortcutWorkspace = ShortcutWorkspace()) async throws -> [URL] {
        let (reader, passwordUse) = try await openReader(archive, password: password, workspace: workspace)
        let named = namedItems(onlyItems)
        let selection = try plan(reader.entries, onlyItems: named)
        try Task.checkCancellation()

        try FileManager.default.createDirectory(at: workspace.root, withIntermediateDirectories: true)
        let run = workspace.root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try ExtractHereService.makeStagingFolder(run)
        // Locked before anything goes in: `sweep` leaves a locked folder whatever its age.
        let runLock = OpenedFolderLock(run)
        if runLock == nil { logger.error("Cannot lock a Shortcuts run folder; the run goes on unlocked") }
        do {
            let staging = run.appendingPathComponent(ShortcutWorkspace.stagingPrefix + UUID().uuidString,
                                                    isDirectory: true)
            try ExtractHereService.makeStagingFolder(staging)
            do {
                try await reader.extract(selection.paths, to: staging, progress: progress)
            } catch let error as ArchiveError where passwordUse.asksAgain(for: error) {
                throw ShortcutActionError.passwordNeeded
            }
            for folder in selection.folders {
                try FileManager.default.createDirectory(at: staging.appendingPathComponent(folder, isDirectory: true),
                                                        withIntermediateDirectories: true)
            }
            try Task.checkCancellation()
            var topLevel: [URL] = []
            var placed: [String: URL] = [:]
            for name in try FileManager.default.contentsOfDirectory(atPath: staging.path).sorted() {
                let item = staging.appendingPathComponent(name)
                let url = try UniquePlacement.place(item, named: name, in: run, isDirectory: isDirectory(item),
                                                    fileSystem: workspace.fileSystem)
                if isRealItem(url) { topLevel.append(url) }
                placed[name] = url
            }
            // The items are in place: a staging that won't go (a locked item) is left to the sweep.
            do { try workspace.removeItem(staging) } catch {
                logRunProblem("Cannot remove a finished run's staging", error)
            }
            // The run's age counts from its end: a long extract isn't swept for being old.
            do { try FileManager.default.setAttributes([.modificationDate: workspace.now()], ofItemAtPath: run.path) } catch {
                logger.error("Cannot date a finished run: \((error as NSError).domain, privacy: .public) \((error as NSError).code)")
            }
            let results = named.isEmpty ? topLevel : namedResults(named, placed: placed)
            // Nothing to hand on (every item was a symlink, say): nothing to hold for a day either.
            guard !results.isEmpty else {
                do { try workspace.removeItem(run) } catch {
                    logger.error("Cannot remove an empty run: \((error as NSError).domain, privacy: .public) \((error as NSError).code)")
                }
                withExtendedLifetime(runLock) {}  // Held until the run is gone.
                return []
            }
            if let runLock { workspace.heldRuns.hold(runLock, endedAt: workspace.now()) }
            return results
        } catch {
            do { try workspace.removeItem(run) } catch let removal {
                logger.error("Cannot remove a failed run: \((removal as NSError).domain, privacy: .public) \((removal as NSError).code)")
            }
            withExtendedLifetime(runLock) {}  // Held until the run is gone.
            throw error
        }
    }

    /// Which password a run opened its archive with, and so which engine errors mean "ask for one".
    struct PasswordUse: Equatable, Sendable {
        /// No password was typed or remembered.
        var isNone: Bool
        /// The password came from the Keychain (none was typed).
        var isRemembered: Bool

        /// The archive needs a password and has none, or the remembered one is wrong: Shortcuts asks
        /// instead of failing. A typed wrong password stays `.wrongPassword`.
        func asksAgain(for error: ArchiveError) -> Bool {
            (error == .passwordRequired && isNone) || (error == .wrongPassword && isRemembered)
        }
    }

    /// Opens `archive` with the resolved password (`resolvePassword`), throwing
    /// `ShortcutActionError.passwordNeeded` when `PasswordUse.asksAgain` says so; other errors pass
    /// through. The returned use maps the same errors from later engine calls.
    static func openReader(_ archive: URL, password: String?,
                           workspace: ShortcutWorkspace) async throws -> (any ArchiveReading, PasswordUse) {
        let resolved = resolvePassword(password, for: archive, workspace: workspace)
        let use = PasswordUse(isNone: resolved == nil, isRemembered: resolved != nil && (password?.isEmpty ?? true))
        do {
            let reader = try await workspace.open(archive, resolved)
            return (reader, use)
        } catch let error as ArchiveError where use.asksAgain(for: error) {
            throw ShortcutActionError.passwordNeeded
        }
    }

    /// The explicit password when not empty, else the Keychain's for this standardized path, else nil.
    static func resolvePassword(_ password: String?, for archive: URL, workspace: ShortcutWorkspace) -> String? {
        if let password, !password.isEmpty { return password }
        let remembered = workspace.rememberedPassword(archive.standardizedFileURL)
        return remembered?.isEmpty == false ? remembered : nil
    }

    /// `onlyItems` as entry paths, normalized as the engine normalizes paths (KernirCore's
    /// `EntryPath.normalize` is internal): NUL left out, NFC, then "/"-separated with empty, "."
    /// and ".." components dropped (so no leading or trailing "/"). Ones with nothing left are left out.
    static func namedItems(_ onlyItems: [String]?) -> [String] {
        let slash = UInt8(ascii: "/"), dot = UInt8(ascii: ".")
        return (onlyItems ?? []).compactMap { item -> String? in
            let composed = String(decoding: item.utf8.filter { $0 != 0 }, as: UTF8.self)
                .precomposedStringWithCanonicalMapping
            let parts = Array(composed.utf8).split(separator: slash, omittingEmptySubsequences: true)
                .filter { !$0.elementsEqual([dot]) && !$0.elementsEqual([dot, dot]) }
            return parts.isEmpty ? nil : String(decoding: Array(parts.joined(separator: [slash])), as: UTF8.self)
        }
    }

    /// The named items in the finished run, found through their placed top-level item: those that
    /// exist, in the given order, each once. Each component is looked at in turn (lstat): an item
    /// that is a symlink, or lies under one, is left out, so no result leads out of the run.
    private static func namedResults(_ named: [String], placed: [String: URL]) -> [URL] {
        let slash = UInt8(ascii: "/")
        var seen = Set<String>()
        var results: [URL] = []
        for item in named where seen.insert(item).inserted {
            let parts = Array(item.utf8).split(separator: slash).map { String(decoding: $0, as: UTF8.self) }
            guard let first = parts.first, var url = placed[first] else { continue }
            var status = stat()
            var isReal = lstat(url.path, &status) == 0 && status.st_mode & S_IFMT != S_IFLNK
            for part in parts.dropFirst() where isReal {
                url.appendPathComponent(part)
                isReal = lstat(url.path, &status) == 0 && status.st_mode & S_IFMT != S_IFLNK
            }
            guard isReal else { continue }
            results.append(URL(fileURLWithPath: url.path, isDirectory: status.st_mode & S_IFMT == S_IFDIR))
        }
        return results
    }

    /// A real folder (never through a symlink).
    private static func isDirectory(_ url: URL) -> Bool {
        var status = stat()
        return lstat(url.path, &status) == 0 && status.st_mode & S_IFMT == S_IFDIR
    }

    /// Something at `url` that is not a symlink (lstat).
    private static func isRealItem(_ url: URL) -> Bool {
        var status = stat()
        return lstat(url.path, &status) == 0 && status.st_mode & S_IFMT != S_IFLNK
    }

    /// What to ask the engine for: `paths` (nil: everything) and the folders to make afterwards
    /// (wanted folders left out of `paths` because unwanted metadata is inside them).
    struct Selection: Equatable {
        var paths: [String]?
        var folders: [String]
    }

    /// Wanted entries: inside a named item (or all, when `onlyItems` is nil or empty), and not
    /// hidden metadata unless inside a named metadata item. A named item that matches no entry
    /// throws `ArchiveError.entryNotFound`. Paths compare byte for byte (UTF-8), as `isHidden`
    /// does: a combining mark after a "/" must not hide the separator, nor join two names.
    static func plan(_ entries: [ArchiveEntry], onlyItems: [String]?) throws -> Selection {
        let named = namedItems(onlyItems)
        func isInside(_ path: String, _ item: String) -> Bool {
            let path = path.utf8, item = item.utf8
            guard path.starts(with: item) else { return false }
            let rest = path.dropFirst(item.count)
            return rest.isEmpty || rest.first == UInt8(ascii: "/")
        }
        for item in named where !entries.contains(where: { isInside($0.path, item) }) {
            throw ArchiveError.entryNotFound(item)
        }
        func isSelected(_ path: String) -> Bool { named.isEmpty || named.contains { isInside(path, $0) } }
        func isWanted(_ path: String) -> Bool {
            isSelected(path) && (!isHidden(path) || named.contains { isHidden($0) && isInside(path, $0) })
        }
        let unwanted = entries.filter { isSelected($0.path) && !isWanted($0.path) }
        if named.isEmpty && unwanted.isEmpty { return Selection(paths: nil, folders: []) }
        var dirty = Set<String>()
        for entry in unwanted {
            var parent = entry.parentPath
            while !parent.isEmpty, dirty.insert(parent).inserted { parent = ArchiveEntry.parentPath(of: parent) }
        }
        var paths: [String] = []
        var folders: [String] = []
        var emitted = Set<String>()
        for entry in entries where isWanted(entry.path) {
            if entry.isDirectory && dirty.contains(entry.path) { folders.append(entry.path); continue }
            var parent = entry.parentPath
            var covered = false
            while !parent.isEmpty {
                if emitted.contains(parent) { covered = true; break }
                parent = ArchiveEntry.parentPath(of: parent)
            }
            if !covered, emitted.insert(entry.path).inserted { paths.append(entry.path) }
        }
        return Selection(paths: paths, folders: folders)
    }

    /// Finder metadata as the app hides it: core's `isMacOSMetadata`, or inside a `._` folder.
    static func isHidden(_ path: String) -> Bool {
        let bytes = path.utf8
        return ArchiveEntry.isMacOSMetadata(path: path) || bytes.starts(with: "._".utf8) || bytes.contains("/._".utf8)
    }

    /// Removes stale output: run folders directly in `root` and inputs directly in `root/in`, last
    /// modified more than `maximumAge` ago (a run folder is dated when its run ends). A run folder
    /// that still holds a `.staging-*` folder may be a live run past `maximumAge` (its date stays at
    /// its start): it goes only after `maximumUnfinishedAge` (a crash's leftovers). A folder whose
    /// lock (`OpenedFolderLock`) someone holds is left whatever its age: a live run or input, this
    /// process's (`extract`, `ShortcutsIntentFile`, `heldRuns`) or another's; the sweep takes the
    /// lock itself and deletes through it (`OpenedFolderLock.removeFolder`: nothing by path, so a
    /// folder swapped in after the check stays). First it lets go of `heldRuns` that ended more
    /// than `maximumUnfinishedAge` ago. `in` itself stays. Never follows a symlink, never looks
    /// deeper or outside `root`, only touches the user's own folders. Best effort. Every Shortcuts action's perform calls it first,
    /// and the app at launch (`sweepAtLaunch`), so output of the last action doesn't wait for the next one.
    static func sweep(workspace: ShortcutWorkspace) {
        let now = workspace.now()
        workspace.heldRuns.release(endedBefore: now.addingTimeInterval(-workspace.maximumUnfinishedAge))
        let inbox = workspace.root.appendingPathComponent(ShortcutWorkspace.inboxName, isDirectory: true)
        for url in items(in: workspace.root) where url.lastPathComponent != ShortcutWorkspace.inboxName {
            let isUnfinished = items(in: url).contains { $0.lastPathComponent.hasPrefix(ShortcutWorkspace.stagingPrefix) }
            removeIfStale(url, olderThan: isUnfinished ? workspace.maximumUnfinishedAge : workspace.maximumAge, now: now)
        }
        guard ownFolderStatus(inbox) != nil else { return }
        for url in items(in: inbox) {
            removeIfStale(url, olderThan: workspace.maximumAge, now: now)
        }
    }

    /// The launch-time sweep (App/macOS and App/iOS app delegates call it): `sweep` off the main
    /// thread at utility priority, so launch never waits for it. Does nothing when `root` doesn't
    /// exist yet (no action ever ran); never throws, problems are logged like the sweep's own.
    /// Returns the task so tests can wait for it; the app ignores it.
    @discardableResult
    static func sweepAtLaunch(workspace: ShortcutWorkspace = ShortcutWorkspace()) -> Task<Void, Never> {
        Task.detached(priority: .utility) {
            guard ownFolderStatus(workspace.root) != nil else { return }
            sweep(workspace: workspace)
        }
    }

    /// The items directly in `folder` (listed only when it is a real folder of the user's own).
    private static func items(in folder: URL) -> [URL] {
        guard ownFolderStatus(folder) != nil,
              let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return [] }
        return names.map { folder.appendingPathComponent($0, isDirectory: true) }
    }

    /// `url`'s lstat when it is a real folder (not a symlink) the user owns.
    private static func ownFolderStatus(_ url: URL) -> stat? {
        var status = stat()
        guard lstat(url.path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR, status.st_uid == getuid() else { return nil }
        return status
    }

    private static func removeIfStale(_ url: URL, olderThan maximumAge: TimeInterval, now: Date) {
        guard let status = ownFolderStatus(url),
              now.timeIntervalSince(Date(timeIntervalSince1970: TimeInterval(status.st_mtimespec.tv_sec))) > maximumAge,
              // A live run's or input's folder is locked by whoever uses it: left alone. Checked again once
              // locked: a folder swapped in after the look isn't removed.
              let lock = OpenedFolderLock(url, expecting: status), lock.isHolding(url)
        else { return }
        if !lock.removeFolder(named: url.lastPathComponent, in: url.deletingLastPathComponent()) {
            logger.error("Cannot sweep stale output: something in it stays")
        }
    }
}
