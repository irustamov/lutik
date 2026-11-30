import Foundation
import os

/// Which archive item a tracked file stands for, so Update replaces only that item without asking,
/// never a different item that later took its path.
enum OpenedItemIdentity: Equatable, Sendable {
    /// An item of the archive as last read or saved (not removed, not replaced, nothing pending),
    /// by what the archive says of it: the same path in a different saved archive, such as one
    /// another app rewrote before a Revert, holds a different item. Two items
    /// with the same size, date and kind can't be told apart this way, nor can items the archive
    /// gives no size or date for.
    case saved(size: Int64?, modified: Date?, isDirectory: Bool)
    /// A pending addition, by the file on disk it adds (`url`): the user's own file, a file in an
    /// added folder, or a snapshot an Update put in.
    case added(URL)
}

/// The copies of archive files handed to other apps to open, each in a `Kernir-<UUID>` folder of
/// its own. The document owns them until it closes, not the model: Revert to
/// Saved and a failed reopen after a save replace the model, so the document hands this to every
/// model it makes. Only `close()`, or `discard(_:)` for a cancelled open, deletes the copies.
@MainActor
final class OpenedFiles {
    private nonisolated static let logger = Logger(subsystem: "com.kernir.app", category: "openedFiles")
    /// A copy handed to another app, or a new item another app left in its folder, with a size and
    /// modification date: as last seen when tracked, as found when `changed()` reports it.
    struct File: Sendable, Equatable {
        /// The archive path it goes back in at: the item's path when it was opened; for a new
        /// item, its name in that item's folder, until an Update puts it in under another name.
        var path: String
        /// The copy on disk, in a `Kernir-<UUID>` folder of its own, or the new item next to it.
        let url: URL
        var size: Int64?
        var modified: Date?
        /// The archive items at `path` it stands for: the item the copy was made from, as it was
        /// then, and each item an Update put in from it, so Update may replace these, and only
        /// these, without asking, also after an Update was undone. Empty for a
        /// new item, which may be named like an archive item it has nothing to do with: an export,
        /// a renamed copy.
        var itsItems: [OpenedItemIdentity] = []
    }

    /// Where the `Kernir-<UUID>` folders go: the folder given, else `defaultParent`, looked up on first use, so an
    /// `OpenedFiles` that never copies makes no folder. Tests pass a folder of their own.
    nonisolated var parent: URL { givenParent ?? Self.defaultParent }
    private nonisolated let givenParent: URL?
    /// The copies handed out, in opening order, until `close()` (or `discard(_:)` for a cancelled one).
    private(set) var files: [File] = []
    /// The `Kernir-<UUID>` folders holding `files`, until `close()` (or `discard(_:)`).
    private var directories: [URL] = []
    /// The flock(2) on each of `directories`, by path, taken when it was made: the launch sweep (`removeLeftovers`) of
    /// a second instance (`open -n`) leaves a folder held. Dropped (released) once the folder is deleted, or with this.
    private var directoryLocks: [String: OpenedFolderLock] = [:]
    /// Set by `close()`: a copy still being made is then deleted, never tracked.
    private(set) var isClosed = false
    /// How many saves `rebaseItems` took in: a copy still being made during one stands for no
    /// item, since the item it was made from may since have been saved over.
    private(set) var saves = 0
    /// The model tracking these files (`adopt(by:)`), and the renames it has not saved.
    private var owner: ObjectIdentifier?
    private var unsavedRenames: [String: String] = [:]
    /// The archive path, in the archive as saved, of each file an unsaved rename moved, or that was tracked
    /// under one at its new path: where a model reading the saved archive puts it back. A file not listed
    /// is at its saved path already, such as a copy of an item that had a rename's new name all along.
    private var savedPaths: [URL: String] = [:]
    /// The archive path of each copy still being made (`copy(named:path:item:asOf:from:)`), by the URL it gets
    /// once made: a rename, or its undo or redo, meanwhile moves it as it moves `files`.
    private var making: [URL: String] = [:]
    /// The new items `markSeen` took on (Don't Update) and no Update put in since (`markUpdated`): named like
    /// an archive item they have nothing to do with, maybe, so they move only with a folder above them
    /// (`renameItems`), never through a rename of a file they share the name of.
    private(set) var keptNewItems: Set<URL> = []
    /// The copies watched while the archive is open (`watch(_:debounce:apply:)`), by URL, each with what
    /// was last put in from it or seen of it: the bytes the copy held when it was made, or the last Update.
    private var watchers: [URL: (watcher: OpenedFileWatcher, baseline: OpenedFileWatcher.Content?)] = [:]
    /// Set by `holdChanges()` while a save is in flight: what the watch finds then waits for `releaseChanges()`.
    private(set) var isHoldingChanges = false
    /// How many watched changes went in (`noteWatchedUpdate()`), by any model: the close check
    /// (`ArchiveDocument.canClose`) asks again when one went in while it asked.
    private(set) var watchedUpdates = 0
    /// The watched copies whose change a save in flight held back, in the order found.
    private var heldChanges: [URL] = []
    /// The watched copies whose change a read-only archive holds for Save As (`ArchiveModel.heldUpdates`), each
    /// with the SHA-256 of the bytes held, nil when unknown. Holding doesn't move a copy's baseline, so the same
    /// bytes as the baseline, but not as held (the change undone), go on to the watch's `apply`, which lets the
    /// held change go, instead of being taken as seen while it stays held.
    private var heldForSaveAs: [URL: Data?] = [:]
    /// The watched copies an Update Revert took back (`forgetUnsavedUpdates()`), whose next look takes the bytes
    /// they hold then as their baseline, unseen (`unseenBaselines`), instead of handing them on.
    private var needsBaseline: Set<URL> = []
    /// The watched copies whose baseline holds bytes Revert took back: the same bytes again (a touch) make no
    /// step, but stay unseen, for the close review to offer.
    private var unseenBaselines: Set<URL> = []
    /// What the Updates since the last save took as seen (`markUpdated`), for `adopt(by:)` to take back: the
    /// size and date each file was seen with before its first such Update; none for a new item they began tracking.
    private var seenBeforeUpdates: [URL: Stamp] = [:]
    /// Makes one copy or snapshot, off the main actor. Tests swap it.
    var copyItem: @Sendable (_ source: URL, _ destination: URL) throws -> Void = {
        try FileManager.default.copyItem(at: $0, to: $1)
    }

    nonisolated init(in parent: URL? = nil) {
        givenParent = parent
    }

    // MARK: - Where the copies go

    /// The folder of the copies in the per-user cache folder (macOS).
    nonisolated static let openWithFolderName = "Kernir-OpenWith"
    /// How old a `Kernir-<UUID>` folder must be for the launch sweep (`removeLeftovers`) to delete it: a crashed
    /// run's, not one another instance still uses.
    nonisolated static let leftoverMaxAge: TimeInterval = 24 * 60 * 60

    /// Where `OpenedFiles()` puts its copies. On macOS the `Kernir-OpenWith` folder of the per-user cache folder
    /// (`openWithFolder`): Preview detaches a copy inside the opening app's sandbox container (its tmp, Caches, …),
    /// showing Save As on ⌘S, but saves a copy in the per-user cache folder in place, which is outside the container
    /// yet writable from the sandbox. The temporary folder when there is none (iOS, or the folder can't be made).
    nonisolated static let defaultParent: URL = {
        #if os(macOS)
        return OpenedFiles.parent(cacheDirectory: OpenedFiles.userCacheDirectory(),
                                  temporaryDirectory: FileManager.default.temporaryDirectory)
        #else
        return FileManager.default.temporaryDirectory
        #endif
    }()

    /// The `Kernir-OpenWith` folder of `cacheDirectory`, made when missing; `temporaryDirectory` when
    /// `cacheDirectory` is nil or the folder can't be made there, or something else (a file, a symlink) has its name.
    nonisolated static func parent(cacheDirectory: URL?, temporaryDirectory: URL) -> URL {
        guard let cacheDirectory else { return temporaryDirectory }
        let folder = cacheDirectory.appendingPathComponent(openWithFolderName, isDirectory: true)
        if !isRealFolder(folder) {
            guard (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)) != nil,
                  isRealFolder(folder) else { return temporaryDirectory }
        }
        return folder
    }

    /// Whether `url` is a folder itself, not a symlink to one (lstat).
    private nonisolated static func isRealFolder(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }

    #if os(macOS)
    /// The per-user cache folder, `confstr(_CS_DARWIN_USER_CACHE_DIR)`: `/var/folders/…/C/<bundle id>/` in the
    /// sandbox. Nil when confstr fails.
    nonisolated static func userCacheDirectory() -> URL? {
        let size = confstr(_CS_DARWIN_USER_CACHE_DIR, nil, 0)
        guard size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard confstr(_CS_DARWIN_USER_CACHE_DIR, &buffer, size) == size else { return nil }
        let path = String(cString: buffer)
        guard path.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// `openWithFolderName` in the per-user cache folder, not made here; nil when confstr fails.
    nonisolated static let openWithFolder: URL? =
        userCacheDirectory()?.appendingPathComponent(openWithFolderName, isDirectory: true)
    #endif

    /// At launch: deletes the `Kernir-<UUID>` folders of `folder` last modified more than `age` before `now`, with
    /// what they hold: copies a crashed run left (`close()` deletes the rest). Folders only, never through a symlink
    /// (`folder` itself included). A folder with anything in it modified after the folder was created stays
    /// (`isUntouched`): a copy the user edited, whose edit never went back into the archive. So does one a live
    /// `OpenedFiles` holds the flock(2) of (another instance's); the sweep holds it while it looks and deletes, and
    /// deletes through it (`OpenedFolderLock.removeFolder`), never by path.
    nonisolated static func removeLeftovers(in folder: URL, olderThan age: TimeInterval = leftoverMaxAge,
                                            now: Date = Date()) {
        for leftover in leftovers(in: folder, olderThan: age, now: now) { remove(leftover, in: folder) }
    }

    /// `removeLeftovers` for a folder of run folders, each a `Kernir-<UUID>` parent of copy folders (the tests'
    /// `Kernir-OpenWith-Tests`, `ArchiveDocument.openedFilesParent`): each run folder last modified more than `age`
    /// before `now` (a crashed run's) is swept as a copies' folder first, then taken itself by the same rules, its
    /// age as listed before (its own deletions date it now): once empty, or holding only copies untouched since it
    /// was made. One holding an edited copy stays; recent ones (a live run's) and symlinks are left alone. A run
    /// folder is locked (`OpenedFolderLock`) before its copy folders are swept, and stays locked until it is taken or
    /// left: one whose lock another holds (a live run holds its own, `ArchiveDocument.openedFilesParent`) is left
    /// whole, whatever its age. A run folder that is a mount point is never listed (`leftovers`), so never entered.
    nonisolated static func removeLeftoverRuns(in folder: URL, olderThan age: TimeInterval = leftoverMaxAge,
                                               now: Date = Date()) {
        for run in leftovers(in: folder, olderThan: age, now: now) {
            // Checked again once locked: a folder swapped in after the listing, before the lock, isn't swept.
            guard let lock = OpenedFolderLock(run.url, expecting: run.info), lock.isHolding(run.url) else { continue }
            removeLeftovers(in: run.url, olderThan: age, now: now)
            remove(run, in: folder, lockedBy: lock)
        }
    }

    /// A `Kernir-<UUID>` folder `removeLeftovers` found old enough: its lstat then.
    struct Leftover {
        let name: String
        let url: URL
        let info: stat
    }

    /// The real `Kernir-<UUID>` folders of `folder` (a symlink, `folder` included, isn't followed) last modified more
    /// than `age` before `now`, on `folder`'s own volume: a volume mounted at such a name (its root's st_dev is the
    /// mounted volume's) is never listed, so neither sweep enters or empties it, nor the copy folders on it. `deviceOf`:
    /// the volume of each folder listed (its st_dev); tests put one on another volume with it, as they mount nothing.
    nonisolated static func leftovers(in folder: URL, olderThan age: TimeInterval, now: Date,
                                      deviceOf: OpenedFolderLock.DeviceOf = OpenedFolderLock.realDevice) -> [Leftover] {
        var folderInfo = stat()
        guard lstat(folder.path, &folderInfo) == 0, (folderInfo.st_mode & S_IFMT) == S_IFDIR,
              let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return [] }
        return names.compactMap { name in
            guard name.hasPrefix("Kernir-"), let id = UUID(uuidString: String(name.dropFirst("Kernir-".count))),
                  "Kernir-\(id.uuidString)" == name else { return nil }
            let url = folder.appendingPathComponent(name, isDirectory: true)
            var info = stat()
            guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
                  deviceOf(name, info) == folderInfo.st_dev,
                  now.timeIntervalSince(Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))) > age
            else { return nil }
            return Leftover(name: name, url: url, info: info)
        }
    }

    /// Deletes `leftover` (in `folder`) if it is still the folder listed, nobody holds its lock, and it is untouched.
    /// `held`: its lock, already taken (by `removeLeftoverRuns`; a second flock of it would fail).
    private nonisolated static func remove(_ leftover: Leftover, in folder: URL,
                                           lockedBy held: OpenedFolderLock? = nil) {
        guard let lock = held ?? OpenedFolderLock(leftover.url, expecting: leftover.info) else { return }
        // Looked at only once locked: no live instance can touch the folder between the look and the delete.
        // `isUntouched` reads by path, so the lock is checked again after it: a folder swapped in for the look is
        // caught while it is still there. One swapped in and put back during the look isn't (a narrow window, and
        // only by someone moving folders here on purpose).
        guard isUntouched(leftover.url, createdAt: leftover.info.st_birthtimespec), lock.isHolding(leftover.url)
        else { return }
        _ = lock.removeFolder(named: leftover.name, in: folder)
    }

    /// Whether nothing in `folder` (at any depth, symlinks not followed) was modified after `created`, the folder's
    /// creation: a copy keeps its source's date, and an edit, in place or by a safe save, dates the file later. The
    /// drag-out folders' rule (`ArchiveDragOutFolders.mayRemove`: changed files keep the folder), without a record. An
    /// item that can't be read keeps the folder, and so does a subfolder that can't be listed.
    private nonisolated static func isUntouched(_ folder: URL, createdAt created: timespec) -> Bool {
        // The URL enumerator, not the path one: that one skips a subfolder it can't list without a word, which would
        // pass for untouched. Any error ends the look, and the folder stays.
        var failed = false
        guard let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [], options: [],
                                                              errorHandler: { _, _ in
                                                                  failed = true
                                                                  return false
                                                              })
        else { return false }
        // Finder's `.DS_Store` (the folder opened in Finder) is no edit.
        for case let url as URL in enumerator where url.lastPathComponent != ".DS_Store" {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { return false }
            let modified = info.st_mtimespec
            if modified.tv_sec > created.tv_sec
                || (modified.tv_sec == created.tv_sec && modified.tv_nsec > created.tv_nsec) {
                return false
            }
        }
        return !failed
    }

    /// Copies `source` as `name` into a fresh `Kernir-<UUID>` folder and tracks it as the copy of
    /// the archive item `item` at archive path `path`, or of no item when a save came after `saves`
    /// (the count when `item` was taken). The copy runs off the main actor: `source` can be the
    /// user's own big file on a slow volume. Throws `CancellationError`, leaving nothing behind,
    /// when the task is cancelled or `close()` comes first, before or during the copy.
    func copy(_ source: URL, named name: String, path: String, item: OpenedItemIdentity,
              asOf saves: Int) async throws -> URL {
        try await copy(named: name, path: path, item: item, asOf: saves) { source }
    }

    /// `copy(_:named:path:item:asOf:)` of the file `source` returns, such as the item extracted. From the
    /// call on, the copy goes where renames take `path`: a rename, or its undo or redo, while `source` runs or
    /// the copy is made moves it as it moves a tracked copy (`renameItems`), so it is tracked at its item's
    /// path then, and Revert finds it at the saved one.
    func copy(named name: String, path: String, item: OpenedItemIdentity, asOf saves: Int,
              from source: @MainActor () async throws -> URL) async throws -> URL {
        try checkOpen()
        let url = cloneURL(named: name)
        making[url] = path
        noteSavedPath(of: url, at: path)
        defer { making[url] = nil }
        do {
            let clone = try await clone(try await source(), to: url)
            files.append(File(path: making[url] ?? path, url: clone.url, size: clone.copy?.size,
                              modified: clone.copy?.modified, itsItems: saves == self.saves ? [item] : []))
            return clone.url
        } catch {
            savedPaths[url] = nil
            throw error
        }
    }

    /// A clone of `file` as it is now, named `name` (by default its own name) in a fresh
    /// `Kernir-<UUID>` folder, for Update to put in the archive: the other app can go on writing
    /// the copy itself while the archive is saved. `seen` is `file` with the size
    /// and modification date it had before the clone, the bytes the clone holds. `digest`, for a watched
    /// copy (`watch(_:debounce:apply:)`), is the SHA-256 of the clone's bytes (nil when it can't be read),
    /// so what the watch compares a later change with is what went in. Only `close()`
    /// deletes the snapshot, and `changed()` never looks in its folder. Throws as `copy` does, and
    /// `fileReadUnknown` when the file changed during the clone twice running.
    func snapshot(of file: File, named name: String? = nil) async throws -> (url: URL, seen: File, digest: Data?) {
        let clone = try await clone(file.url, to: cloneURL(named: name ?? file.url.lastPathComponent))
        var seen = file
        seen.size = clone.source.size
        seen.modified = clone.source.modified
        guard watchers[file.url] != nil else { return (clone.url, seen, nil) }
        let digest = await OpenedFileWatcher.content(of: clone.url)?.digest
        // Closed, or cancelled, while it was hashed: the snapshot goes, as `clone` would have it.
        do {
            try checkOpen()
        } catch {
            discardSnapshot(clone.url)
            throw error
        }
        return (clone.url, seen, digest)
    }

    /// Watches the copy at `url` (one `copy` made) while the archive is open: once it has been quiet for
    /// `debounce` after another app wrote it, its size, date and SHA-256 are compared with what was last
    /// put in from it or seen of it. The same bytes (a touch, an autosave of nothing new) are taken as
    /// seen and make no step; new bytes go to `apply`, which puts them in (`ArchiveModel.applyWatchedChange`)
    /// and returns true, or false to leave them to the close review. A copy already watched, or not
    /// tracked, is left as it is. Returns after a first look at the copy: its bytes, as made, are then what
    /// a change is compared with, and a write before the watch began went to `apply`. `close()` and
    /// `discard(_:)` stop the watch.
    /// macOS only (`OpenedFileWatcher`): on iOS nothing is watched, and the rest of the watch API is inert.
    #if os(macOS)
    func watch(_ url: URL, debounce: Duration = .milliseconds(500),
               apply: @escaping @MainActor (File) async -> Bool) async {
        guard !isClosed, watchers[url] == nil, files.contains(where: { $0.url == url }) else { return }
        let watcher = OpenedFileWatcher(url: url, debounce: debounce) { [weak self] in
            await self?.copyMayHaveChanged(url, apply: apply)
        }
        watchers[url] = (watcher, nil)
        await watcher.start()
    }
    #endif

    /// What the watched copy at `url` is compared with: what was last put in from it or seen of it, as far
    /// as it is known (nil before a first look, or when it couldn't be read).
    func baseline(of url: URL) -> OpenedFileWatcher.Content? {
        watchers[url]?.baseline
    }

    /// False while the baseline of the watched copy at `url` holds bytes an Update Revert took back put in, or
    /// is still to be looked up after that Revert (`forgetUnsavedUpdates()`): bytes the model reading the archive
    /// as saved doesn't have, so the same bytes again still go in. True otherwise.
    func isBaselineInModel(_ url: URL) -> Bool {
        !needsBaseline.contains(url) && !unseenBaselines.contains(url)
    }

    /// True while the copy at `url` is watched (`watch(_:debounce:apply:)`).
    func isWatched(_ url: URL) -> Bool {
        watchers[url] != nil
    }

    /// A save is in flight: what the watch finds from now on, and an Update whose snapshot is still being
    /// made (`holdChange(of:)`), waits for `releaseChanges()`. The save adopts the written archive, with no
    /// pending edits (`ArchiveModel.didSave`): put in now, the change would be dropped.
    func holdChanges() {
        // One hold at a time: NSDocument runs one save at a time (autosave and ⌘S queue), a split save holds once
        // it is past its checks (`ArchiveDocument.saveSplit`), and a refused one never holds. A second hold would
        // be released by the first save's `releaseChanges()`.
        assert(!isHoldingChanges, "holdChanges() while a save already holds the changes")
        isHoldingChanges = true
    }

    /// The save is done (or failed): each copy whose change was held is looked at again at once, and its change
    /// goes to its watch's `apply`, against the model and archive there are then. Returns the task running those
    /// looks, done once each change went in or was left; nil when no change was held. A closing save waits for
    /// it: `close()` deletes the copies.
    @discardableResult
    func releaseChanges() -> Task<Void, Never>? {
        isHoldingChanges = false
        #if os(macOS)
        let looks = heldChanges.compactMap { watchers[$0]?.watcher }
        heldChanges = []
        guard !looks.isEmpty else { return nil }
        return Task { for watcher in looks { await watcher.lookAgain() } }
        #else
        heldChanges = []
        return nil
        #endif
    }

    /// True when the watch of the copy at `url` has no look pending or running. For tests.
    func isWatchIdle(_ url: URL) -> Bool {
        #if os(macOS)
        watchers[url]?.watcher.isIdle ?? true
        #else
        true
        #endif
    }

    /// How many looks the watch of the copy at `url` ran. For tests.
    func looks(at url: URL) -> Int {
        #if os(macOS)
        watchers[url]?.watcher.looks ?? 0
        #else
        0
        #endif
    }

    /// Looks at the watched copy at `url` again at once, and returns once that look is done. For tests.
    func lookAgain(at url: URL) async {
        #if os(macOS)
        await watchers[url]?.watcher.lookAgain()
        #endif
    }

    /// A watched change went in (`ArchiveModel.applyWatchedChange`): counted in `watchedUpdates`.
    func noteWatchedUpdate() {
        watchedUpdates += 1
    }

    /// Keeps the change of the watched copy at `url` for `releaseChanges()`. Only while `isHoldingChanges`.
    func holdChange(of url: URL) {
        guard isHoldingChanges, watchers[url] != nil, !heldChanges.contains(url) else { return }
        heldChanges.append(url)
    }

    /// True while the change of the copy at `url` waits for `releaseChanges()`.
    func hasHeldChange(_ url: URL) -> Bool {
        heldChanges.contains(url)
    }

    /// The model holds the change of the copy at `url` for Save As, its bytes' SHA-256 `digest` (nil when
    /// unknown), or no longer holds one (`held` false). See `heldForSaveAs`. Only a watched copy counts as held:
    /// one no longer watched (`discard(_:)`, `close()`) is left out, though the model may still hold its change.
    func noteHeldForSaveAs(_ url: URL, digest: Data?, held: Bool = true) {
        if held, watchers[url] != nil {
            heldForSaveAs.updateValue(digest, forKey: url)
        } else if !held {
            heldForSaveAs.removeValue(forKey: url)
        }
    }

    /// True while the model holds the change of the copy at `url` for Save As (`noteHeldForSaveAs`).
    func isHeldForSaveAs(_ url: URL) -> Bool {
        heldForSaveAs.keys.contains(url)
    }

    /// A watched copy was written, or may have been: see `watch(_:debounce:apply:)`. While a save is in flight
    /// (`holdChanges()`), it is looked at once the save is done instead.
    #if os(macOS)
    private func copyMayHaveChanged(_ url: URL, apply: @MainActor (File) async -> Bool) async {
        if isHoldingChanges { return holdChange(of: url) }
        guard let watcher = watchers[url]?.watcher, let file = files.first(where: { $0.url == url }),
              let stamp = Self.stamp(of: url) else { return }
        let isAsSeen = stamp == Stamp(size: file.size, modified: file.modified)
        // Seen as it is, and what it holds known: nothing to do.
        if isAsSeen, !needsBaseline.contains(url), let baseline = watchers[url]?.baseline,
           Stamp(size: baseline.size, modified: baseline.modified) == stamp { return }
        guard let content = await OpenedFileWatcher.content(of: url) else {
            // Unreadable, or written while it was read: looked at again later, unless it is gone.
            if Self.stamp(of: url) != nil { watcher.retryLater() }
            return
        }
        guard watchers[url]?.watcher === watcher, var found = files.first(where: { $0.url == url }) else { return }
        if needsBaseline.remove(url) != nil {
            // Revert took back the Update these bytes, or ones before them, came from: they are what a later
            // change is compared with, unseen, so the close review still offers them.
            // Against the file as it is now: a look begun before the Revert read it with the Update's stamp.
            watchers[url]?.baseline = content
            if Stamp(size: content.size, modified: content.modified) != Stamp(size: found.size, modified: found.modified) {
                unseenBaselines.insert(url)
            }
            return
        }
        if isAsSeen {
            // The bytes it was made with, or ones seen at the close review (Don't Update): what a later change
            // is compared with, while they are still what it holds.
            if Stamp(size: content.size, modified: content.modified) == Stamp(size: found.size, modified: found.modified) {
                watchers[url]?.baseline = content
            }
            return
        }
        found.size = content.size
        found.modified = content.modified
        // Held for Save As with other bytes than these (nil digest: unknown).
        let isHeldOtherwise = heldForSaveAs[url].map { $0 != content.digest } ?? false
        if let baseline = watchers[url]?.baseline, baseline.digest == content.digest, !isHeldOtherwise {
            // Bytes Revert took back stay for the close review; any others the same bytes are seen. A copy whose
            // change is held for Save As, back to its baseline bytes (the change undone), goes on to `apply`,
            // which lets the held change go (`ArchiveModel.holdWatchedChange`).
            if !unseenBaselines.contains(url) { markSeen(found, digest: content.digest) }
            return
        }
        // A save began while the copy was hashed.
        if isHoldingChanges { return holdChange(of: url) }
        // An Update sets the baseline (`markUpdated(_:digest:)`), from the bytes its snapshot holds.
        _ = await apply(found)
    }
    #endif

    /// Stops watching the copies in `folder`, or every copy.
    private func stopWatching(in folder: String? = nil) {
        for url in watchers.keys where folder == nil || url.deletingLastPathComponent().path == folder {
            #if os(macOS)
            watchers[url]?.watcher.stop()
            #endif
            watchers[url] = nil
            heldChanges.removeAll { $0 == url }
            heldForSaveAs.removeValue(forKey: url)
            needsBaseline.remove(url)
            unseenBaselines.remove(url)
        }
    }

    /// Deletes a snapshot (`snapshot(of:named:)`) Update made but won't put in, with its `Kernir-<UUID>`
    /// folder, rather than keep a full copy of a maybe big file until `close()`. A copy's
    /// folder, or one these files never made, is left.
    func discardSnapshot(_ url: URL) {
        let directory = url.deletingLastPathComponent()
        guard let index = directories.firstIndex(where: { $0.path == directory.path }),
              !files.contains(where: { $0.url.deletingLastPathComponent().path == directory.path }) else { return }
        try? FileManager.default.removeItem(at: directory)
        directories.remove(at: index)
        directoryLocks[directory.path] = nil
    }

    /// What to ask about, in two parts. First the tracked copies that still exist and whose size
    /// or modification date differs from when they were last seen, in opening order. Then, folder
    /// by folder in opening order and by name within each, the items another app left in a copy's
    /// folder: an export, a Save As, a renamed copy. Each goes in beside the copy's
    /// item, at that item's archive folder. A missing copy isn't reported: renamed, it shows up as
    /// a new item; deleted, there's nothing to keep. Hidden items (.DS_Store, lock and swap files)
    /// aren't reported. Each comes with the size and modification date found now, so `markSeen`
    /// takes as seen only what the user was shown.
    func changed() -> [File] {
        let changed = files.compactMap { file -> File? in
            guard let stamp = Self.stamp(of: file.url), stamp != Stamp(size: file.size, modified: file.modified)
            else { return nil }
            var found = file
            found.size = stamp.size
            found.modified = stamp.modified
            return found
        }
        return changed + folders().flatMap(newItems(in:))
    }

    /// True for a copy handed out or an item taken on by `markSeen`; false for a new item
    /// `changed()` found next to one.
    func isTracked(_ file: File) -> Bool {
        files.contains { $0.url == file.url }
    }

    /// True when `file` is a tracked copy seen with the size and modification date it carries: these bytes
    /// were taken in since it was reported, such as by the watch's Update while the close review asked.
    func isSeen(_ file: File) -> Bool {
        files.contains { $0.url == file.url && $0.size == file.size && $0.modified == file.modified }
    }

    /// Takes the size and modification date `file` carries as seen, without looking at the disk
    /// again, so a change made since it was reported is reported again. A tracked file keeps its
    /// `path` and `itsItems` as they are now, and a new item in a copy's folder is tracked from then
    /// on, like a copy, at its path there now (`path(of:)`): a rename since `changed()` reported it
    /// may have moved either. A watched copy takes `digest`, the SHA-256 of these bytes, as what a later
    /// change is compared with; without one, its watch looks at it (`watch(_:debounce:apply:)`) to find out.
    func markSeen(_ file: File, digest: Data? = nil) {
        unseenBaselines.remove(file.url)
        if let index = files.firstIndex(where: { $0.url == file.url }) {
            files[index].size = file.size
            files[index].modified = file.modified
        } else {
            var file = file
            file.path = path(of: file)
            if track(file) { keptNewItems.insert(file.url) }
        }
        if let digest {
            watchers[file.url]?.baseline = .init(size: file.size, modified: file.modified, digest: digest)
        } else {
            #if os(macOS)
            watchers[file.url]?.watcher.noteEvent()
            #endif
        }
    }

    /// Takes `file` as an Update put it in: its size and modification date as seen, its `path` and
    /// `itsItems` as they are now, so set with no suspension since `path(of:)` was read. A new item
    /// is tracked from then on. A watched copy takes `digest`, the SHA-256 of the bytes put in, as what a
    /// later change is compared with; without one (unknown), its watch looks at it to find out, as for `markSeen`.
    func markUpdated(_ file: File, digest: Data?) {
        unseenBaselines.remove(file.url)
        needsBaseline.remove(file.url)
        if watchers[file.url] != nil {
            watchers[file.url]?.baseline = digest.map { .init(size: file.size, modified: file.modified, digest: $0) }
            #if os(macOS)
            if digest == nil { watchers[file.url]?.watcher.noteEvent() }
            #endif
        }
        keptNewItems.remove(file.url)
        // Kept until a save writes it: a model reading the archive as saved (Revert) takes it back (`adopt(by:)`).
        if let index = files.firstIndex(where: { $0.url == file.url }) {
            if seenBeforeUpdates[file.url] == nil {
                seenBeforeUpdates[file.url] = Stamp(size: files[index].size, modified: files[index].modified)
            }
            files[index] = file
        } else if track(file) {
            seenBeforeUpdates[file.url] = Stamp(size: nil, modified: nil)
        }
    }

    /// The archive path `file` goes back in at now: a tracked file's own, a new item's in its copy's
    /// folder's archive folder. A rename since `changed()` reported it may have moved either.
    func path(of file: File) -> String {
        if let tracked = files.first(where: { $0.url == file.url }) { return tracked.path }
        let folder = file.url.deletingLastPathComponent().path
        guard let archiveFolder = folders().first(where: { $0.folder.path == folder })?.archiveFolder
        else { return file.path }
        return Self.path(of: file.url.lastPathComponent, in: archiveFolder)
    }

    /// `file` as it goes back in now: at `path(of:)`, with a tracked file's `itsItems` as they are now (a save
    /// since `changed()` reported it may have rebased them), and its size and modification date as reported.
    func current(_ file: File) -> File {
        var current = file
        current.path = path(of: file)
        if let tracked = files.first(where: { $0.url == file.url }) { current.itsItems = tracked.itsItems }
        return current
    }

    /// Tracks `new`, an item another app left in a copy's folder, from then on, like a copy. False when
    /// `new` isn't in a copy's folder, and isn't tracked.
    @discardableResult
    private func track(_ new: File) -> Bool {
        guard folders().contains(where: { $0.folder.path == new.url.deletingLastPathComponent().path })
        else { return false }
        files.append(new)
        noteSavedPath(of: new.url, at: new.path, isNewItem: true)
        return true
    }

    /// Sets the `itsItems` of every tracked file that has some to what `transform` returns for it:
    /// a save makes the items it saved `.saved`, and the rest no item's. Counts the save.
    func rebaseItems(_ transform: (File) -> [OpenedItemIdentity]) {
        saves += 1
        for index in files.indices where !files[index].itsItems.isEmpty {
            files[index].itsItems = transform(files[index])
        }
    }

    /// Sets the `path` of every tracked file to what `transform` returns for it: View > Text Encoding
    /// listed the archive's names anew, and each file goes back in at its item's new name.
    func renamePaths(_ transform: (String) -> String) {
        for index in files.indices {
            files[index].path = transform(files[index].path)
        }
        for (url, path) in making { making[url] = transform(path) }
    }

    /// Moves the `path` of every tracked file at or beneath the archive path `oldPath` to `newPath`
    /// (`ArchiveModel.remap`): a rename, or its undo or redo, took the item or a folder above it there,
    /// and each file goes back in at its item's new path. Files in `kept` stay: the undo or redo of a
    /// rename passes the files that stayed when the rename (or its undo) was applied, so it moves back
    /// only those that moved then, and those tracked since (made or kept under the name it undoes),
    /// never a copy of another item that had `oldPath` all along. A kept new item (`markSeen`)
    /// moves only when `oldPath` is a folder above it, never when it is its own path: a file rename, or its
    /// undo, would take it onto another item. Returns the files that stay now, for the step
    /// after.
    @discardableResult
    func renameItems(from oldPath: String, to newPath: String, keeping kept: Set<URL> = []) -> Set<URL> {
        var stayed = Set<URL>()
        func move(_ url: URL, from path: String) -> String {
            let moved = kept.contains(url) || (keptNewItems.contains(url) && path == oldPath) ? path
                : ArchiveModel.remap([path], from: oldPath, to: newPath).first ?? path
            if moved.unicodeScalars.elementsEqual(path.unicodeScalars) {
                stayed.insert(url)
                return path
            }
            if savedPaths[url] == nil, !unsavedRenames.isEmpty { savedPaths[url] = path }
            return moved
        }
        for index in files.indices {
            files[index].path = move(files[index].url, from: files[index].path)
        }
        // A copy still being made moves as it would once tracked.
        for (url, path) in making { making[url] = move(url, from: path) }
        return stayed
    }

    /// Tells these files the renames `owner`, the model tracking them, has not saved
    /// (`ArchiveChangeSet.renamedPaths`). Ignored from a model already replaced.
    func noteUnsavedRenames(_ renames: [String: String], by owner: ObjectIdentifier) {
        guard owner == self.owner else { return }
        unsavedRenames = renames
    }

    /// `owner` wrote its edits, or adopted a new listing: every file's path is where the archive now
    /// has its item, so `adopt(by:)` leaves them all. Ignored from a model already replaced.
    func noteArchiveSaved(by owner: ObjectIdentifier) {
        guard owner == self.owner else { return }
        unsavedRenames = [:]
        savedPaths = [:]
        seenBeforeUpdates = [:]
    }

    /// A new model (`owner`) tracks these files, read from the archive as saved: Revert to Saved, or a
    /// reread after a reopen failed. Each file an unsaved rename of the previous model moved, or that was
    /// tracked under one, goes back to the path the saved archive has its item at; the
    /// rest stay, a copy of an item that had a rename's new name all along included. What an Update since the
    /// last save took as seen is taken back (`forgetUnsavedUpdates()`).
    func adopt(by owner: ObjectIdentifier) {
        self.owner = owner
        unsavedRenames = [:]
        forgetUnsavedUpdates()
        let saved = savedPaths
        savedPaths = [:]
        guard !saved.isEmpty else { return }
        for index in files.indices {
            if let path = saved[files[index].url] { files[index].path = path }
        }
        for (url, path) in making { making[url] = saved[url] ?? path }
    }

    /// Revert to Saved discards the Updates since the last save, as it does any edit: the model reading the
    /// archive as saved has none of them. Each copy they put in goes back to the size and date it was seen with
    /// before them, so the close review reports it again (`changed()`); its watch looks at it at once and takes
    /// the bytes it holds as its baseline, unseen (`needsBaseline`), so a touch puts nothing in, and only new
    /// bytes make an Update. A new item they put in is reported at its path as tracked.
    private func forgetUnsavedUpdates() {
        for index in files.indices {
            let url = files[index].url
            guard let stamp = seenBeforeUpdates[url] else { continue }
            files[index].size = stamp.size
            files[index].modified = stamp.modified
            guard watchers[url] != nil else { continue }
            needsBaseline.insert(url)
            unseenBaselines.remove(url)
            #if os(macOS)
            let watcher = watchers[url]?.watcher
            Task { await watcher?.lookAgain() }
            #endif
        }
        seenBeforeUpdates = [:]
    }

    /// Keeps where the file at `url`, tracked now (or being copied) at `path`, is in the archive as saved,
    /// for `adopt(by:)`: a copy of an item at the path an unsaved rename gave the item
    /// (`RenameMap.sourcePath(ofFinal:)`); a new item, `isNewItem`, only where a rename of a folder above
    /// it took it, never through a rename of a file it happens to share the new name of, such as an export
    /// "b.txt" after a.txt → b.txt.
    private func noteSavedPath(of url: URL, at path: String, isNewItem: Bool = false) {
        guard !unsavedRenames.isEmpty else { return }
        let renames = RenameMap(unsavedRenames)
        let saved: String
        if isNewItem {
            let folder = ArchiveModel.parentPath(of: path)
            guard !folder.isEmpty else { return }
            let name = String(String.UnicodeScalarView(path.unicodeScalars.dropFirst(folder.unicodeScalars.count + 1)))
            saved = Self.path(of: name, in: renames.sourcePath(ofFinal: folder))
        } else {
            saved = renames.sourcePath(ofFinal: path)
        }
        if !saved.unicodeScalars.elementsEqual(path.unicodeScalars) { savedPaths[url] = saved }
    }

    /// The archive path of `name` in the archive folder `folder` ("" at the top).
    private static func path(of name: String, in folder: String) -> String {
        folder.isEmpty ? name : folder + "/" + name
    }

    /// Deletes the copy at `url` that `copy` made, with its `Kernir-<UUID>` folder, and forgets it:
    /// an open cancelled after the copy, before any app got it. Pass only urls `copy(_:named:path:item:asOf:)`
    /// returned: the folder of any other url is deleted when this tracks it, and a url in no tracked
    /// folder is left alone.
    func discard(_ url: URL) {
        let folder = url.deletingLastPathComponent().path
        guard let index = directories.firstIndex(where: { $0.path == folder }) else { return }
        stopWatching(in: folder)
        try? FileManager.default.removeItem(at: directories.remove(at: index))
        directoryLocks[folder] = nil
        for file in files where file.url.deletingLastPathComponent().path == folder {
            savedPaths[file.url] = nil
            seenBeforeUpdates[file.url] = nil
        }
        files.removeAll { $0.url.deletingLastPathComponent().path == folder }
        keptNewItems = keptNewItems.filter { $0.deletingLastPathComponent().path != folder }
    }

    /// Deletes every copy's folder and forgets them; a copy still being made is deleted once it's
    /// done. Call when the document closes.
    func close() {
        isClosed = true
        stopWatching()
        for directory in directories { try? FileManager.default.removeItem(at: directory) }
        directories = []
        directoryLocks = [:]
        files = []
        savedPaths = [:]
        making = [:]
        keptNewItems = []
        seenBeforeUpdates = [:]
    }

    /// The copies' folders, each once, in opening order, with the archive folder their items go in.
    private func folders() -> [(folder: URL, archiveFolder: String)] {
        var folders: [(folder: URL, archiveFolder: String)] = []
        for file in files {
            let folder = file.url.deletingLastPathComponent()
            if !folders.contains(where: { $0.folder.path == folder.path }) {
                folders.append((folder, ArchiveModel.parentPath(of: file.path)))
            }
        }
        return folders
    }

    /// The items in `folder` that aren't tracked and aren't hidden, by name, as new files of the
    /// archive folder `archiveFolder`, seen as they are now.
    private func newItems(in folder: (folder: URL, archiveFolder: String)) -> [File] {
        let tracked = files.filter { $0.url.deletingLastPathComponent().path == folder.folder.path }
            .map(\.url.lastPathComponent)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.folder.path)) ?? []
        return names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.compactMap { name in
            guard !name.hasPrefix("."), !tracked.contains(name) else { return nil }
            let url = folder.folder.appendingPathComponent(name)
            guard (try? url.resourceValues(forKeys: [.isHiddenKey]))?.isHidden != true,
                  let stamp = Self.stamp(of: url) else { return nil }
            return File(path: Self.path(of: name, in: folder.archiveFolder), url: url, size: stamp.size,
                        modified: stamp.modified)
        }
    }

    /// Where a clone named `name` goes: in a fresh `Kernir-<UUID>` folder, not made yet.
    private func cloneURL(named name: String) -> URL {
        parent.appendingPathComponent("Kernir-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent(name, isDirectory: false)
    }

    /// Clones `source` to `url` (`cloneURL(named:)`) off the main actor, and keeps its fresh
    /// `Kernir-<UUID>` folder for `close()` to delete. `source` is stamped before and after the clone; if it
    /// changed meanwhile, the clone may hold a mix of two saves, so it's made once more, and a
    /// second change throws `fileReadUnknown` rather than keep bytes nobody saved. Returns the
    /// source's stamp from before the clone it kept, and the clone's own. Throws
    /// `CancellationError`, leaving nothing behind, when the task is cancelled or `close()` comes
    /// first, before or during the clone.
    private func clone(_ source: URL, to url: URL) async throws
        -> (url: URL, source: Stamp, copy: Stamp?) {
        try checkOpen()
        let directory = url.deletingLastPathComponent()
        let copyItem = copyItem
        // Blocking file I/O (a big file on a slow volume) runs on a dispatch queue, not on a thread of the
        // cooperative pool every other task needs.
        let qos = DispatchQoS.QoSClass(rawValue: qos_class_t(UInt32(Task.currentPriority.rawValue))) ?? .default
        let cloned = await withCheckedContinuation {
            (continuation: CheckedContinuation<Result<(URL, Stamp, Stamp?, OpenedFolderLock?), any Error>, Never>) in
            DispatchQueue.global(qos: qos).async {
                continuation.resume(returning: Result {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    // Held from the start: the sweep only takes folders a day old, so none is taken before this.
                    let lock = OpenedFolderLock(directory)
                    if lock == nil {
                        // Not fatal: the lock only keeps another instance's launch sweep off the folder, which waits
                        // a day and leaves edited copies anyway; failing the open (out of descriptors, say) is worse.
                        Self.logger.error("Cannot lock an Open With copy folder; the copy goes on unlocked")
                    }
                    for attempt in 1...2 {
                        let before = Self.stamp(of: source)
                        try copyItem(source, url)
                        if let before, before == Self.stamp(of: source) {
                            return (url, before, Self.stamp(of: url), lock)
                        }
                        if attempt == 1 { try FileManager.default.removeItem(at: url) }
                    }
                    throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: source.path])
                })
            }
        }
        do {
            // A clone made for a closed document or a cancelled task would never be deleted.
            try checkOpen()
            let made = try cloned.get()
            directories.append(directory)
            directoryLocks[directory.path] = made.3
            return (made.0, made.1, made.2)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    private func checkOpen() throws {
        if isClosed || Task.isCancelled { throw CancellationError() }
    }

    /// A file's size and modification date, as `File` keeps them.
    private struct Stamp: Sendable, Equatable {
        var size: Int64?
        var modified: Date?
    }

    /// Size and modification date read from disk now (no cached resource values); nil if it's gone.
    private nonisolated static func stamp(of url: URL) -> Stamp? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        return Stamp(size: (attributes[.size] as? NSNumber)?.int64Value,
                     modified: attributes[.modificationDate] as? Date)
    }
}

/// An advisory lock (flock(2)) on a `Kernir-<UUID>` copy folder itself, so no lock file is needed: `OpenedFiles` holds
/// one on each folder it keeps, and the launch sweep (`OpenedFiles.removeLeftovers`) takes it before deleting, so the
/// sweep of a second instance (`open -n`) never deletes a folder in use. Released with the object (closing its
/// descriptor), or with the process. `PreviewRootLock`'s (macOS), for both platforms.
final class OpenedFolderLock: Sendable {
    private let descriptor: Int32
    /// The volume of an item `removeFolder(named:in:)` would empty or delete, by its name and its stat: its st_dev,
    /// which a mount point has of the volume mounted there, never of its parent's.
    typealias DeviceOf = @Sendable (_ name: String, _ info: stat) -> dev_t
    /// The real `DeviceOf`: the stat's own st_dev.
    static let realDevice: DeviceOf = { _, info in info.st_dev }
    /// `realDevice`, except in tests, which put an item on another volume with it, as they mount nothing.
    private let deviceOf: DeviceOf

    /// Locks the existing folder `folder`; nil if it isn't a real folder (a symlink isn't followed), another holder
    /// has it, or, given `expected`, it isn't the folder `expected` describes (lstat) any more.
    init?(_ folder: URL, expecting expected: stat? = nil, deviceOf: @escaping DeviceOf = OpenedFolderLock.realDevice) {
        let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              expected.map({ $0.st_dev == info.st_dev && $0.st_ino == info.st_ino }) ?? true,
              flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(fd)
            return nil
        }
        descriptor = fd
        self.deviceOf = deviceOf
    }

    /// Whether the folder at `folder` now is the one locked (lstat, a symlink isn't followed), not one moved there
    /// since in its place. `PreviewRootLock.isHolding`'s check.
    func isHolding(_ folder: URL) -> Bool {
        var held = stat()
        var current = stat()
        return fstat(descriptor, &held) == 0 && lstat(folder.path, &current) == 0
            && held.st_dev == current.st_dev && held.st_ino == current.st_ino
    }

    /// Deletes the locked folder if `parent` (opened O_NOFOLLOW) still has it as `name`: what it holds first, through
    /// the locked descriptor (`removeContents`), then the folder itself, by `unlinkat` in `parent`, the name checked
    /// against the lock again right before. Nothing goes by path, so a symlink or another folder swapped in is never
    /// followed or deleted. A locked folder on another volume than `parent` (a volume mounted at `name`) is never
    /// emptied (tested through `deviceOf`: tests mount nothing). Each folder in it, the locked one too, is made u+rwx
    /// before it is emptied, a 0000 one too (`removeContents`). False if anything stays.
    ///
    /// Only `parent`'s last component is opened O_NOFOLLOW: a symlink in a component above it is followed. Accepted:
    /// the system's own paths have them (`/var` -> `/private/var`, above the temporary and per-user cache folders),
    /// so a no-follow chain would need the path resolved first, which follows them all the same. And whatever
    /// `parent` resolves to, only an entry that is the locked folder itself (same device and inode) is deleted. What
    /// a symlink swapped in above `parent` could do is point the whole sweep (list, lock, look, delete) at another
    /// folder's day-old untouched `Kernir-<UUID>` folders, and making it takes the user's own rights over the cache
    /// folder.
    func removeFolder(named name: String, in parent: URL) -> Bool {
        let parentDescriptor = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parentDescriptor >= 0 else { return false }
        defer { Darwin.close(parentDescriptor) }
        var held = stat()
        var parentInfo = stat()
        // A mount point's st_dev is the mounted volume's, never its parent's.
        guard fstat(descriptor, &held) == 0, fstat(parentDescriptor, &parentInfo) == 0 else { return false }
        let device = deviceOf(name, held)
        guard device == parentInfo.st_dev, holds(name, in: parentDescriptor),
              Self.removeContents(of: descriptor, named: name, on: device, deviceOf: deviceOf) else { return false }
        return holds(name, in: parentDescriptor) && unlinkat(parentDescriptor, name, AT_REMOVEDIR) == 0
    }

    /// Whether `name` in the folder open as `parent` is the locked folder itself (a symlink isn't followed).
    private func holds(_ name: String, in parent: Int32) -> Bool {
        var held = stat()
        var current = stat()
        return fstat(descriptor, &held) == 0 && fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0
            && held.st_dev == current.st_dev && held.st_ino == current.st_ino
    }

    /// Deletes what the folder open as `folder` holds, depth first, each item relative to its folder's descriptor:
    /// a symlink is unlinked, never followed; a subfolder is opened O_NOFOLLOW, emptied, then removed. Each folder is
    /// made u+rwx first (`ExclusiveCopy.removeItem`'s rule: an archive's 0555 folder empties too, where a removal
    /// would stop), a subfolder by name with AT_SYMLINK_NOFOLLOW, so a symlink's target is never changed. So a 0000
    /// subfolder is emptied and removed too: only the sweep's `isUntouched` (it can't look into one) keeps a folder
    /// holding one. A folder only partly removed (false) keeps the u+rwx modes given so far. A folder on another
    /// volume than `device` (the locked folder's: a mount point; `deviceOf` tells, `folderName` being the folder's own
    /// name) is never entered and stays: a subfolder is checked by name before its mode changes, and again once open.
    /// A volume mounted at that name between the by-name check and the chmod gets the chmod (a race not closed here),
    /// though it is still never entered. False if anything stays.
    private static func removeContents(of folder: Int32, named folderName: String, on device: dev_t,
                                       deviceOf: DeviceOf) -> Bool {
        var own = stat()
        // A volume mounted in its place between the by-name look and the open: never entered (the caller's by-name
        // chmod may have reached it, the race the doc admits).
        guard fstat(folder, &own) == 0, deviceOf(folderName, own) == device else { return false }
        if own.st_mode & S_IRWXU != S_IRWXU {
            _ = fchmod(folder, (own.st_mode & 0o7777) | S_IRWXU)
        }
        // A descriptor of its own for the listing (its own read offset); closedir closes it.
        let listing = openat(folder, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard listing >= 0 else { return false }
        guard let directory = fdopendir(listing) else {
            Darwin.close(listing)
            return false
        }
        var names: [[CChar]] = []
        while let entry = readdir(directory) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) { bytes in
                Array(bytes.bindMemory(to: CChar.self).prefix(Int(entry.pointee.d_namlen))) + [0]
            }
            if name != [46, 0] && name != [46, 46, 0] { names.append(name) }  // Not "." or "..".
        }
        closedir(directory)
        var removedAll = true
        for name in names {
            var info = stat()
            guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                removedAll = false
                continue
            }
            if info.st_mode & S_IFMT != S_IFDIR {
                if unlinkat(folder, name, 0) != 0 { removedAll = false }
                continue
            }
            // Another volume mounted here: never crossed into. A non-UTF-8 name decodes with replacement characters;
            // only the `deviceOf` seam reads the name (`realDevice` ignores it), so nothing else depends on it.
            let itemName = String(decoding: name.dropLast().map { UInt8(bitPattern: $0) }, as: UTF8.self)
            guard deviceOf(itemName, info) == device else {
                removedAll = false
                continue
            }
            if info.st_mode & S_IRWXU != S_IRWXU {  // One that can't be listed or emptied, too.
                _ = fchmodat(folder, name, (info.st_mode & 0o7777) | S_IRWXU, AT_SYMLINK_NOFOLLOW)
            }
            let subfolder = openat(folder, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard subfolder >= 0 else {
                removedAll = false
                continue
            }
            // Each level holds one descriptor: a tree deeper than the descriptor limit fails to open a level, so
            // the removal reports false and the folder is kept.
            let emptied = removeContents(of: subfolder, named: itemName, on: device, deviceOf: deviceOf)
            Darwin.close(subfolder)
            if !emptied || unlinkat(folder, name, AT_REMOVEDIR) != 0 { removedAll = false }
        }
        return removedAll
    }

    deinit { Darwin.close(descriptor) }  // Closing the only descriptor releases the flock.
}
