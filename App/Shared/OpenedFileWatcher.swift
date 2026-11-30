import CryptoKit
import Foundation

/// Watches one copy handed to another app (`OpenedFiles.watch`) while the archive is open, and calls
/// `onSettled` once when the watch starts, then once the copy has been quiet for `debounce` after a change.
/// Three sources, since editors
/// save in different ways: a file presenter for coordinated writes (Cocoa apps, also their safe-save
/// renames), a vnode watch on the copy itself for plain in-place writes and touches, and one on the copy's
/// folder for editors that write a new file and rename it over the copy, which replaces the copy's inode.
/// What changed, if anything, is for `onSettled` to find out: a burst of events, or one with nothing new,
/// gives at most one call. A change while `onSettled` runs gives one more call after it. `stop()` cancels
/// the task `onSettled` runs in, a hash of the copy with it.
@MainActor
final class OpenedFileWatcher {
    // Watching is macOS-only: on iOS a file presenter must be removed whenever the app goes to the background.
    // The content digest below serves snapshots on both.
    #if os(macOS)
    /// The copy watched.
    let url: URL
    private let debounce: Duration
    private let onSettled: @MainActor () async -> Void
    /// The file presenter, the vnode watches and the look pending or running, which `stop()` lets go.
    private let resources = Resources()
    /// The inode `resources.fileSource` watches: a rename over the copy puts another one at its path.
    private var watchedInode: UInt64?
    private var isSettling = false
    private var needsAnotherLook = false
    /// How long a copy that couldn't be read waits for its next look (`retryLater()`): doubling up to
    /// 30 s, and nil again after any event.
    private var retryDelay: Duration?
    private var needsRetry = false
    private(set) var isWatching = false

    init(url: URL, debounce: Duration, onSettled: @escaping @MainActor () async -> Void) {
        self.url = url
        self.debounce = debounce
        self.onSettled = onSettled
    }

    /// A watcher let go without `stop()` (its `OpenedFiles` went away) still lets its file presenter and
    /// vnode watches go. Nonisolated: an isolated deinit needs a newer runtime than the deployment target.
    deinit {
        resources.release()
    }

    /// Starts watching, and looks at the copy once right away (no debounce), returning once that look is
    /// done; a second call does nothing.
    func start() async {
        guard !isWatching else { return }
        isWatching = true
        let presenter = Presenter(url: url) { [weak self] moved in
            Task { @MainActor in
                guard let self, self.isWatching else { return }
                // Moved away: the copy's path is what goes back in, so the presenter stays on it.
                if moved { self.registerPresenterAgain() }
                self.noteEvent()
            }
        }
        resources.presenter = presenter
        NSFileCoordinator.addFilePresenter(presenter)
        resources.folderSource = Self.source(for: url.deletingLastPathComponent(), mask: .write) { [weak self] in
            guard let self else { return }
            // A rename over the copy replaced its inode: watch the new one.
            self.watchFile()
            self.noteEvent()
        }
        watchFile()
        // The first look counts as running from here: an event before it starts asks for another look
        // after it (`noteEvent()`) instead of cancelling it, so it is done when this returns.
        isSettling = true
        let firstLook = schedule(after: nil)
        #if DEBUG
        firstLookScheduled?(self)
        #endif
        await firstLook.value
    }

    #if DEBUG
    /// Runs in `start()` once its first look is scheduled and before that look can run (a task of its own,
    /// on the main actor too): a test stops the watch there, at a known point. For tests, which build Debug:
    /// no release build has it.
    var firstLookScheduled: (@MainActor (OpenedFileWatcher) -> Void)?
    #endif

    /// Stops watching for good and lets the file presenter go; a look pending or running is cancelled.
    func stop() {
        guard isWatching else { return }
        isWatching = false
        resources.release()
        watchedInode = nil
        // A look cancelled before it ran never gets to clear this itself (`settle()` does only once it runs).
        isSettling = false
    }

    /// Something happened to the copy, or may have: (re)starts the debounce.
    func noteEvent() {
        guard isWatching else { return }
        retryDelay = nil
        needsRetry = false
        if isSettling {
            needsAnotherLook = true
            return
        }
        schedule(after: debounce)
    }

    /// Looks at the copy again at once, with no debounce, and returns once that look is done: a change it held
    /// back (a save in flight, `OpenedFiles.holdChanges()`) is for it to find again. A look running is waited
    /// for first, and this one comes right after it.
    func lookAgain() async {
        guard isWatching else { return }
        retryDelay = nil
        needsRetry = false
        while isSettling, let running = resources.pending {
            await running.value
            guard isWatching else { return }
        }
        // Running from here, as the first look is (`start()`): an event meanwhile asks for another look after
        // it instead of cancelling it.
        isSettling = true
        await schedule(after: nil).value
    }

    /// True when no look is pending or running: what the watch last found is all it knows. For tests.
    var isIdle: Bool {
        !isSettling && resources.pending == nil
    }

    /// How many looks ran (`onSettled`), the first one included. For tests.
    private(set) var looks = 0

    /// The copy couldn't be read (written while it was read, say): looks again after a delay that doubles
    /// each time, up to 30 s, until an event (`noteEvent()`) comes first.
    func retryLater() {
        guard isWatching else { return }
        // Never below 100 ms: a zero debounce would double to zero and retry in a tight loop.
        let delay = max(min(retryDelay.map { $0 * 2 } ?? debounce, .seconds(30)), .milliseconds(100))
        retryDelay = delay
        if isSettling {
            needsRetry = true
            return
        }
        schedule(after: delay)
    }

    /// Runs `settle()` after `delay` (at once for nil) in a task kept as `resources.pending` until it is
    /// done, so `stop()` cancels the wait or the look; replaces a look pending.
    @discardableResult
    private func schedule(after delay: Duration?) -> Task<Void, Never> {
        resources.pending?.cancel()
        let task = Task { [weak self] in
            if let delay { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled, let self, self.isWatching else { return }
            await self.settle()
        }
        resources.pending = task
        return task
    }

    private func settle() async {
        isSettling = true
        looks += 1
        await onSettled()
        isSettling = false
        // `resources.pending` until now: no event schedules a look while one runs.
        resources.pending = nil
        guard isWatching else { return }
        if needsAnotherLook {
            needsAnotherLook = false
            needsRetry = false
            schedule(after: debounce)
        } else if needsRetry, let retryDelay {
            needsRetry = false
            schedule(after: retryDelay)
        }
    }

    private func registerPresenterAgain() {
        guard let presenter = resources.presenter else { return }
        NSFileCoordinator.removeFilePresenter(presenter)
        NSFileCoordinator.addFilePresenter(presenter)
    }

    /// Watches the copy's current inode, replacing the watch of an earlier one. A copy that is gone has no
    /// watch until the folder's watch sees it back.
    private func watchFile() {
        guard isWatching else { return }
        let inode = Self.inode(of: url)
        guard resources.fileSource == nil || inode != watchedInode else { return }
        resources.fileSource?.cancel()
        watchedInode = inode
        resources.fileSource = Self.source(for: url, mask: [.write, .extend, .attrib, .delete, .rename, .link]) {
            [weak self] in
            guard let self else { return }
            // Deleted, or renamed away or over: whatever is at the path now may be another inode.
            self.watchFile()
            self.noteEvent()
        }
    }

    private static func inode(of url: URL) -> UInt64? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return UInt64(info.st_ino)
    }

    /// A vnode watch on `url`, its events delivered on the main queue; nil when `url` can't be opened.
    private static func source(for url: URL, mask: DispatchSource.FileSystemEvent,
                               handler: @escaping @MainActor () -> Void) -> (any DispatchSourceFileSystemObject)? {
        let descriptor = open(url.path, O_EVTONLY)
        guard descriptor >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: mask, queue: .main)
        source.setEventHandler { MainActor.assumeIsolated { handler() } }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        return source
    }

    /// The file presenter for coordinated writes. Its callbacks come on a queue of its own and only report.
    private final class Presenter: NSObject, NSFilePresenter, @unchecked Sendable {
        // Immutable after init; NSFilePresenter reads these from any thread.
        private let url: URL
        private let queue: OperationQueue
        private let report: @Sendable (_ moved: Bool) -> Void

        init(url: URL, report: @escaping @Sendable (_ moved: Bool) -> Void) {
            self.url = url
            self.report = report
            queue = OperationQueue()
            queue.maxConcurrentOperationCount = 1
            super.init()
        }

        var presentedItemURL: URL? { url }
        var presentedItemOperationQueue: OperationQueue { queue }

        func presentedItemDidChange() { report(false) }
        func presentedItemDidMove(to newURL: URL) { report(true) }
    }

    /// What `stop()` lets go, in a box the nonisolated `deinit` can reach too. Used on the main actor only,
    /// but for `release()` from `deinit`, when nothing else holds the watcher any more.
    private final class Resources: @unchecked Sendable {
        var presenter: Presenter?
        var fileSource: (any DispatchSourceFileSystemObject)?
        var folderSource: (any DispatchSourceFileSystemObject)?
        /// The debounce or retry waiting, then the look it runs (`settle()`), until that is done.
        var pending: Task<Void, Never>?

        func release() {
            pending?.cancel()
            pending = nil
            if let presenter { NSFileCoordinator.removeFilePresenter(presenter) }
            presenter = nil
            fileSource?.cancel()
            fileSource = nil
            folderSource?.cancel()
            folderSource = nil
        }
    }
    #endif

    // MARK: - Content digest

    /// A file's size and modification date, with the SHA-256 of its bytes, read off the main actor. Nil when
    /// the file is gone, unreadable, or changed while it was read (the digest then may mix two saves), or
    /// when the task is cancelled.
    struct Content: Sendable, Equatable {
        var size: Int64?
        var modified: Date?
        var digest: Data
    }

    nonisolated static func content(of url: URL) async -> Content? {
        let reading = Task.detached(priority: .utility) { readContent(of: url) }
        return await withTaskCancellationHandler { await reading.value } onCancel: { reading.cancel() }
    }

    private nonisolated static func readContent(of url: URL) -> Content? {
        func stamp() -> (Int64?, Date?)? {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
            return ((attributes[.size] as? NSNumber)?.int64Value, attributes[.modificationDate] as? Date)
        }
        guard let before = stamp(), let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hash = SHA256()
        while true {
            guard !Task.isCancelled else { return nil }
            let more: Bool
            do {
                // Each chunk's buffer goes before the next is read, also for a big file.
                more = try autoreleasepool {
                    // Nil, or empty, at the end of the file; only a throw is a failed read.
                    guard let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty else { return false }
                    hash.update(data: chunk)
                    return true
                }
            } catch {
                return nil
            }
            guard more else { break }
        }
        guard let after = stamp(), after.0 == before.0, after.1 == before.1 else { return nil }
        return Content(size: before.0, modified: before.1, digest: Data(hash.finalize()))
    }
}
