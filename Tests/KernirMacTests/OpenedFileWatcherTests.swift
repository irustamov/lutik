import Testing
import AppKit
import CryptoKit
import Foundation
@testable import Kernir
import KernirCore
import os

/// Copies opened in other apps, watched while the archive is open (`OpenedFiles.watch`): each save there
/// becomes one Update step with a snapshot of its own; a touch with the same bytes becomes none.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct OpenedFileWatcherTests {
    private static let entries = [
        ArchiveEntry(path: "docs", isDirectory: true, size: nil, compressedSize: nil, modificationDate: nil),
        ArchiveEntry(path: "docs/notes.txt", isDirectory: false, size: 1, compressedSize: 1, modificationDate: nil),
        ArchiveEntry(path: "docs/todo.txt", isDirectory: false, size: 1, compressedSize: 1, modificationDate: nil),
    ]

    /// Short, so the tests run quickly; the app's is about half a second.
    private static let debounce = Duration.milliseconds(50)

    private let copiesFolder = FileManager.default.temporaryDirectory
        .appendingPathComponent("OpenedFileWatcherTests-\(UUID().uuidString)", isDirectory: true)

    /// A model with "docs/notes.txt" opened as a watched copy, and how many changes the watch handed on.
    @MainActor
    private final class Watched {
        let model: ArchiveModel
        let undoManager: UndoManager
        let url: URL
        var applied = 0
        init(model: ArchiveModel, undoManager: UndoManager, url: URL) {
            self.model = model
            self.undoManager = undoManager
            self.url = url
        }
    }

    /// The undo manager groups by event, as a window's does: each Update makes a group of its own.
    /// `afterApply` runs right after each Update, in the same run-loop pass.
    private func watched(format: ArchiveFormat = .zip, undoManager: UndoManager = UndoManager(),
                         openedFiles: OpenedFiles? = nil, debounce: Duration = Self.debounce,
                         afterApply: @escaping @MainActor (ArchiveModel) -> Void = { _ in }) async throws -> Watched {
        let model = ArchiveModel(reader: FakeReader(entries: Self.entries, format: format), undoManager: undoManager,
                                 openedFiles: openedFiles ?? OpenedFiles(in: copiesFolder))
        let url = try await model.copyForOpening("docs/notes.txt")
        let watched = Watched(model: model, undoManager: undoManager, url: url)
        await model.openedFiles.watch(url, debounce: debounce) { [weak watched] file in
            guard let watched else { return false }
            watched.applied += 1
            let applied = await watched.model.applyWatchedChange(file)
            afterApply(watched.model)
            return applied
        }
        #expect(model.openedFiles.isWatched(url))
        return watched
    }

    private func close(_ watched: Watched) {
        watched.model.openedFiles.close()
        try? FileManager.default.removeItem(at: copiesFolder)
    }

    /// Waits (at most 10 s) until `condition` holds; an issue when it doesn't by then.
    private func waitUntil(_ what: String = "condition", sourceLocation: SourceLocation = #_sourceLocation,
                           _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("Timed out waiting for \(what)", sourceLocation: sourceLocation)
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Lets the watch settle: several debounce periods with no event.
    private func quietPeriod() async throws {
        try await Task.sleep(for: .milliseconds(400))
    }

    private func contents(in watched: Watched) async throws -> String {
        String(decoding: try Data(contentsOf: try await watched.model.localFileURL(for: "docs/notes.txt", purpose: .preview)), as: UTF8.self)
    }

    // MARK: - How other apps save

    /// Overwrites the copy in place, as an editor that doesn't coordinate and keeps the inode.
    private nonisolated static func writeInPlace(_ text: String, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data(text.utf8))
    }

    /// Writes a new file next to the copy and renames it over the copy (vim, many non-Cocoa editors).
    private nonisolated static func writeAndRename(_ text: String, to url: URL) throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).swp~")
        try Data(text.utf8).write(to: temporary)
        guard rename(temporary.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    /// Writes through a file coordinator, as Cocoa apps do, off the main thread.
    private nonisolated static func writeCoordinated(_ text: String, to url: URL) async throws {
        try await Task.detached {
            var coordinationError: NSError?
            var writeError: (any Error)?
            NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: .forReplacing,
                                                             error: &coordinationError) { url in
                do { try Data(text.utf8).write(to: url, options: .atomic) } catch { writeError = error }
            }
            if let error = coordinationError ?? writeError { throw error }
        }.value
    }

    enum Save: CaseIterable, Sendable {
        case coordinated, writeAndRename, inPlace
    }

    private func save(_ text: String, to url: URL, as save: Save) async throws {
        switch save {
        case .coordinated: try await Self.writeCoordinated(text, to: url)
        case .writeAndRename: try Self.writeAndRename(text, to: url)
        case .inPlace: try Self.writeInPlace(text, to: url)
        }
    }

    // MARK: - Tests

    @Test(arguments: Save.allCases)
    func eachSaveIsOneUpdate(_ kind: Save) async throws {
        let watched = try await watched()
        defer { close(watched) }
        try await save("edited in another app", to: watched.url, as: kind)

        try await waitUntil { watched.applied >= 1 }
        try await quietPeriod()
        #expect(watched.applied == 1)
        #expect(watched.model.item(at: "docs/notes.txt")?.isPendingAddition == true)
        #expect(try await contents(in: watched) == "edited in another app")
        #expect(watched.undoManager.undoActionName == "Update “notes.txt”")
        // Applied: the close review has nothing to ask about.
        #expect(watched.model.changedOpenedFiles().isEmpty)

        watched.undoManager.undo()
        #expect(!watched.undoManager.canUndo)
        #expect(watched.model.item(at: "docs/notes.txt")?.isPendingAddition == false)
    }

    @Test func touchWithTheSameBytesIsNoUpdate() async throws {
        let watched = try await watched()
        defer { close(watched) }
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)],
                                              ofItemAtPath: watched.url.path)
        #expect(!watched.model.changedOpenedFiles().isEmpty)

        // Seen once its bytes were compared, with nothing put in.
        try await waitUntil { watched.model.changedOpenedFiles().isEmpty }
        try await quietPeriod()
        #expect(watched.model.changedOpenedFiles().isEmpty)
        #expect(watched.applied == 0)
        #expect(!watched.undoManager.canUndo)
        #expect(watched.model.item(at: "docs/notes.txt")?.isPendingAddition == false)
    }

    @Test func rewriteOfTheUpdatedBytesIsNoSecondUpdate() async throws {
        let watched = try await watched()
        defer { close(watched) }
        try Self.writeInPlace("edited", to: watched.url)
        try await waitUntil { watched.applied == 1 && watched.model.changedOpenedFiles().isEmpty }
        // An autosave writing the same bytes again: seen once compared, and not handed on.
        try Self.writeAndRename("edited", to: watched.url)
        #expect(!watched.model.changedOpenedFiles().isEmpty)
        try await waitUntil { watched.model.changedOpenedFiles().isEmpty }
        try await quietPeriod()
        #expect(watched.model.changedOpenedFiles().isEmpty)
        #expect(watched.applied == 1)
        watched.undoManager.undo()
        #expect(!watched.undoManager.canUndo)
    }

    /// A save reported by the close review, then put in by the watch while the review asked: the review's
    /// Update finds the same bytes in and makes no second step.
    @Test func reviewUpdateAfterTheWatchPutItInIsNoSecondStep() async throws {
        let watched = try await watched()
        defer { close(watched) }
        try Self.writeInPlace("edited", to: watched.url)
        let reported = try #require(watched.model.changedOpenedFiles().first)
        try await waitUntil { watched.applied == 1 && watched.model.changedOpenedFiles().isEmpty }

        #expect(await watched.model.update(from: reported))
        try await quietPeriod()
        #expect(try await contents(in: watched) == "edited")
        // No second step, and no empty one.
        #expect(watched.undoManager.undoActionName == "Update “notes.txt”")
        watched.undoManager.undo()
        #expect(!watched.undoManager.canUndo)
        #expect(watched.model.item(at: "docs/notes.txt")?.isPendingAddition == false)
    }

    @Test func twoUpdatesThenOneUndoLeaveTheFirst() async throws {
        let watched = try await watched()
        defer { close(watched) }
        try Self.writeInPlace("first", to: watched.url)
        try await waitUntil { watched.applied == 1 }
        try await quietPeriod()
        try Self.writeAndRename("second, and longer", to: watched.url)
        try await waitUntil { watched.applied == 2 }
        try await quietPeriod()
        #expect(try await contents(in: watched) == "second, and longer")

        watched.undoManager.undo()
        #expect(try await contents(in: watched) == "first")
        #expect(watched.undoManager.undoActionName == "Update “notes.txt”")
        watched.undoManager.redo()
        #expect(try await contents(in: watched) == "second, and longer")
        watched.undoManager.undo()
        watched.undoManager.undo()
        #expect(watched.model.item(at: "docs/notes.txt")?.isPendingAddition == false)
        // Undo leaves the other app's file as it is: nothing new to ask about at close.
        #expect(watched.model.changedOpenedFiles().isEmpty)
    }

    @Test func appliedUpdateLeavesOnlyTheNormalSaveQuestion() async throws {
        let document = ArchiveDocument()
        let undoManager = try #require(document.undoManager)
        let watched = try await watched(undoManager: undoManager, openedFiles: document.openedFiles)
        document.state.model = watched.model
        defer {
            document.close()
            try? FileManager.default.removeItem(at: copiesFolder)
        }
        #expect(!document.isDocumentEdited)
        try Self.writeInPlace("edited", to: watched.url)
        try await waitUntil { watched.applied == 1 && watched.model.changedOpenedFiles().isEmpty }
        #expect(!document.hasChangedOpenedFiles)
        #expect(document.isDocumentEdited)

        document.openedFiles.close()
        #expect(!document.openedFiles.isWatched(watched.url))
    }

    @Test func changeNotYetAppliedIsStillAskedAboutAtClose() async throws {
        let watched = try await watched(format: .rar)
        defer { close(watched) }
        try Self.writeInPlace("edited", to: watched.url)
        try await waitUntil { watched.applied == 1 }
        try await quietPeriod()
        #expect(watched.model.changedOpenedFiles().map(\.url) == [watched.url])
        #expect(!watched.undoManager.canUndo)
    }

    @Test func closeAndDiscardStopTheWatch() async throws {
        let watched = try await watched()
        defer { close(watched) }
        watched.model.openedFiles.discard(watched.url)
        #expect(!watched.model.openedFiles.isWatched(watched.url))

        let second = try await watched.model.copyForOpening("docs/notes.txt")
        await watched.model.openedFiles.watch(second, debounce: Self.debounce) { _ in
            watched.applied += 1
            return false
        }
        #expect(watched.model.openedFiles.isWatched(second))
        watched.model.openedFiles.close()
        #expect(!watched.model.openedFiles.isWatched(second))
        // Nothing is watched after close: a copy made then isn't tracked, and watch does nothing.
        await watched.model.openedFiles.watch(second, debounce: Self.debounce) { _ in true }
        #expect(!watched.model.openedFiles.isWatched(second))
        #expect(watched.applied == 0)
    }

    // MARK: - One step each, and none twice

    /// A user edit right after the watch's Update, in the same run-loop pass, is a step of its own.
    @Test func updateThenAUserEditInOnePassAreTwoSteps() async throws {
        let watched = try await watched { model in _ = model.remove(["docs/todo.txt"]) }
        defer { close(watched) }
        try Self.writeInPlace("edited", to: watched.url)
        try await waitUntil("the Update") { watched.applied == 1 }
        try await quietPeriod()

        #expect(watched.undoManager.undoActionName == "Delete")
        watched.undoManager.undo()
        #expect(watched.model.item(at: "docs/todo.txt") != nil)
        #expect(watched.undoManager.undoActionName == "Update “notes.txt”")
        #expect(try await contents(in: watched) == "edited")
        watched.undoManager.undo()
        #expect(!watched.undoManager.canUndo)
    }

    /// Two copies changed at once go in as two steps, also when their Updates overlap.
    @Test func twoCopiesAtOnceAreTwoSteps() async throws {
        let undoManager = UndoManager()
        let model = ArchiveModel(reader: FakeReader(entries: Self.entries, format: .zip), undoManager: undoManager,
                                 openedFiles: OpenedFiles(in: copiesFolder))
        defer {
            model.openedFiles.close()
            try? FileManager.default.removeItem(at: copiesFolder)
        }
        let notes = try await model.copyForOpening("docs/notes.txt")
        let todo = try await model.copyForOpening("docs/todo.txt")
        try Self.writeInPlace("notes edited", to: notes)
        try Self.writeInPlace("todo edited", to: todo)
        let changed = model.changedOpenedFiles()
        let first = try #require(changed.first { $0.url == notes })
        let second = try #require(changed.first { $0.url == todo })

        async let notesIn = model.applyWatchedChange(first)
        async let todoIn = model.applyWatchedChange(second)
        let applied = await (notesIn, todoIn)
        #expect(applied.0 && applied.1)
        try await quietPeriod()

        undoManager.undo()
        #expect(undoManager.canUndo)
        #expect([model.item(at: "docs/notes.txt"), model.item(at: "docs/todo.txt")]
            .compactMap { $0 }.filter(\.isPendingAddition).count == 1)
        undoManager.undo()
        #expect(!undoManager.canUndo)
        #expect(model.item(at: "docs/notes.txt")?.isPendingAddition == false)
        #expect(model.item(at: "docs/todo.txt")?.isPendingAddition == false)
    }

    /// The close review reports one save; the watch puts in a later one; the review's Update then finds the
    /// later bytes in already and makes no second step.
    @Test func reviewUpdateOfAnEarlierSaveAfterTheWatchPutInALaterOneIsNoSecondStep() async throws {
        let watched = try await watched()
        defer { close(watched) }
        try Self.writeInPlace("first", to: watched.url)
        let reported = try #require(watched.model.changedOpenedFiles().first)
        try Self.writeAndRename("second, and longer", to: watched.url)
        try await waitUntil("the Update") { watched.applied == 1 && watched.model.changedOpenedFiles().isEmpty }

        #expect(await watched.model.update(from: reported))
        try await quietPeriod()
        #expect(watched.applied == 1)
        #expect(try await contents(in: watched) == "second, and longer")
        #expect(watched.undoManager.undoActionName == "Update “notes.txt”")
        watched.undoManager.undo()
        #expect(!watched.undoManager.canUndo)
    }

    /// Don't Update at the close review, the close cancelled, then a touch: the watch compares the touched
    /// copy with the bytes seen, and hands nothing on.
    @Test func touchAfterDontUpdateIsNoUpdate() async throws {
        let watched = try await watched(format: .rar)
        defer { close(watched) }
        try Self.writeInPlace("edited", to: watched.url)
        try await waitUntil("the refused Update") { watched.applied == 1 }
        try await quietPeriod()
        let reported = try #require(watched.model.changedOpenedFiles().first)
        watched.model.markSeen(reported)
        let digest = Data(SHA256.hash(data: Data("edited".utf8)))
        try await waitUntil("the seen bytes as the baseline") {
            watched.model.openedFiles.baseline(of: watched.url)?.digest == digest
        }

        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)],
                                              ofItemAtPath: watched.url.path)
        #expect(!watched.model.changedOpenedFiles().isEmpty)
        try await waitUntil("the touch seen") { watched.model.changedOpenedFiles().isEmpty }
        try await quietPeriod()
        #expect(watched.applied == 1)
    }

    /// Update at the close review before the watch settles, then the other app writes the same bytes again:
    /// the watch compares them with what the review put in, and makes no step. The debounce is long enough
    /// for the review's Update (a clone and its SHA-256) to finish first.
    @Test func rewriteOfTheBytesTheReviewPutInIsNoUpdate() async throws {
        let watched = try await watched(debounce: .seconds(2))
        defer { close(watched) }
        try Self.writeInPlace("edited", to: watched.url)
        let reported = try #require(watched.model.changedOpenedFiles().first)
        #expect(await watched.model.update(from: reported))
        try Self.writeAndRename("edited", to: watched.url)
        #expect(!watched.model.changedOpenedFiles().isEmpty)

        try await waitUntil("the rewrite seen") { watched.model.changedOpenedFiles().isEmpty }
        try await quietPeriod()
        #expect(watched.model.changedOpenedFiles().isEmpty)
        #expect(watched.applied == 0)
        #expect(watched.undoManager.undoActionName == "Update")
        watched.undoManager.undo()
        #expect(!watched.undoManager.canUndo)
    }

    /// An Update whose snapshot couldn't be hashed leaves the baseline unknown: the watch looks at the copy
    /// again to learn it, so a later touch or a save of the same bytes is no second Update.
    @Test func updateWithoutADigestIsLookedAtAgain() async throws {
        let watched = try await watched()
        defer { close(watched) }
        let openedFiles = watched.model.openedFiles
        let baseline = try #require(openedFiles.baseline(of: watched.url))
        let file = try #require(openedFiles.files.first { $0.url == watched.url })

        openedFiles.markUpdated(file, digest: nil)
        #expect(openedFiles.baseline(of: watched.url) == nil)
        try await waitUntil("the baseline looked up again") { openedFiles.baseline(of: watched.url) != nil }
        #expect(openedFiles.baseline(of: watched.url)?.digest == baseline.digest)
        try await quietPeriod()
        #expect(watched.applied == 0)
    }

    /// The first look runs to its end, and `start()` returns only then, even when an event comes before it
    /// starts: the event asks for another look after it rather than cancelling it.
    @Test func eventBeforeTheFirstLookDoesNotCancelIt() async throws {
        try FileManager.default.createDirectory(at: copiesFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: copiesFolder) }
        let url = copiesFolder.appendingPathComponent("notes.txt")
        try Data("notes".utf8).write(to: url)
        let looks = Looks()
        let watcher = OpenedFileWatcher(url: url, debounce: .seconds(2)) { looks.count += 1 }
        defer { watcher.stop() }

        // The event comes inside `start()`, right after its first look is scheduled and before that look can
        // run (not after a `Task.yield()`, which lets the look, or `start()` itself, run on either side of it).
        watcher.firstLookScheduled = { $0.noteEvent() }
        await watcher.start()
        #expect(looks.count == 1)
        #expect(!watcher.isIdle, "the event asked for another look after the first one")
        try await waitUntil("the second look, one debounce later") { looks.count == 2 }
    }

    /// `stop()` between `start()` and its first look (cancelled before it ran) leaves the watcher idle, not
    /// "settling" for good.
    @Test func stopBeforeTheFirstLookRunsLeavesTheWatcherIdle() async throws {
        try FileManager.default.createDirectory(at: copiesFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: copiesFolder) }
        let url = copiesFolder.appendingPathComponent("notes.txt")
        try Data("notes".utf8).write(to: url)
        let looks = Looks()
        let watcher = OpenedFileWatcher(url: url, debounce: .seconds(2)) { looks.count += 1 }
        defer { watcher.stop() }

        // Stopped inside `start()`, right after its first look is scheduled: that look's task can't have run
        // yet. (A `Task.yield()` here instead lets either run first: the look may run before the stop, or
        // `start()` only after it, and the look then runs.)
        watcher.firstLookScheduled = { $0.stop() }
        await watcher.start()
        #expect(looks.count == 0, "the cancelled look never ran")
        #expect(watcher.isIdle, "stop() left the settling flag set")
    }

    @MainActor
    private final class Looks {
        var count = 0
    }

    /// An item deleted in Lutik isn't brought back by a save in the other app: that is left to the close review.
    @Test func saveAfterTheItemWasDeletedIsNotPutIn() async throws {
        let watched = try await watched()
        defer { close(watched) }
        watched.model.remove(["docs/notes.txt"])
        try Self.writeInPlace("edited", to: watched.url)
        try await waitUntil("the refused Update") { watched.applied == 1 }
        try await quietPeriod()

        #expect(watched.model.item(at: "docs/notes.txt") == nil)
        #expect(watched.undoManager.undoActionName == "Delete")
        #expect(watched.model.changedOpenedFiles().map(\.url) == [watched.url])
    }

    // MARK: - A save in flight holds the change

    /// Quick Look and drag-out read `localFileURL`: never the copy itself. While a change is held (a save in
    /// flight) it gives the archive's bytes, then the Update's once the change goes in.
    @Test func localFileIsNeverTheCopyWhileAChangeIsHeld() async throws {
        let watched = try await watched()
        defer { close(watched) }
        let files = watched.model.openedFiles
        let before = try await contents(in: watched)
        files.holdChanges()
        try Self.writeInPlace("edited", to: watched.url)
        try await waitUntil { files.hasHeldChange(watched.url) }
        #expect(try await watched.model.localFileURL(for: "docs/notes.txt", purpose: .preview) != watched.url)
        #expect(try await contents(in: watched) == before)
        #expect(watched.applied == 0)

        // Done once the held change went in: nothing to wait for after it.
        await files.releaseChanges()?.value
        #expect(watched.applied == 1)
        #expect(watched.model.item(at: "docs/notes.txt")?.isPendingAddition == true)
        #expect(try await watched.model.localFileURL(for: "docs/notes.txt", purpose: .preview) != watched.url)
        #expect(try await contents(in: watched) == "edited")
        #expect(watched.undoManager.undoActionName == "Update “notes.txt”")
    }

    /// An Update whose snapshot ends while a save is in flight puts nothing in then: it goes in once the save is
    /// done.
    @Test func snapshotThatEndsWhileHeldIsAppliedAfterRelease() async throws {
        let watched = try await watched()
        defer { close(watched) }
        let files = watched.model.openedFiles
        let blocker = CopyBlocker()
        defer { blocker.release() }
        files.copyItem = { try blocker.copy($0, to: $1) }
        try Self.writeInPlace("edited", to: watched.url)
        try await waitUntil { blocker.hasEntered }
        files.holdChanges()
        blocker.release()
        try await waitUntil { files.hasHeldChange(watched.url) }
        #expect(watched.model.item(at: "docs/notes.txt")?.isPendingAddition == false)
        #expect(!watched.undoManager.canUndo)

        await files.releaseChanges()?.value
        #expect(watched.model.item(at: "docs/notes.txt")?.isPendingAddition == true)
        #expect(watched.applied == 2)
        #expect(try await contents(in: watched) == "edited")
        #expect(watched.undoManager.undoActionName == "Update “notes.txt”")
    }

    /// Nothing held: the release has no looks to wait for.
    @Test func releaseWithNothingHeldHasNoLooks() async throws {
        let watched = try await watched()
        defer { close(watched) }
        watched.model.openedFiles.holdChanges()
        #expect(watched.model.openedFiles.releaseChanges() == nil)
        #expect(!watched.model.openedFiles.isHoldingChanges)
    }

    // MARK: - A copy that can't be read

    /// A copy that can't be read is looked at again later, never in a tight loop: with no debounce, the retry
    /// still waits at least 100 ms, then twice as long each time (0.1, 0.3, 0.7 s after the first look).
    @Test func unreadableCopyRetriesNoFasterThanTheFloor() async throws {
        let model = ArchiveModel(reader: FakeReader(entries: Self.entries, format: .zip), undoManager: UndoManager(),
                                 openedFiles: OpenedFiles(in: copiesFolder))
        let url = try await model.copyForOpening("docs/notes.txt")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
            model.openedFiles.close()
            try? FileManager.default.removeItem(at: copiesFolder)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        try #require((try? FileHandle(forReadingFrom: url)) == nil, "the copy must be unreadable")
        // Before the first look: the time to the retry is then no less than the retry's own wait.
        let start = ContinuousClock.now
        await model.openedFiles.watch(url, debounce: .zero) { _ in
            Issue.record("an unreadable copy has no change to hand on")
            return false
        }
        #expect(model.openedFiles.looks(at: url) == 1)

        try await waitUntil("the retry") { model.openedFiles.looks(at: url) >= 2 }
        let elapsed = ContinuousClock.now - start
        #expect(model.openedFiles.looks(at: url) >= 2, "looked at again")
        #expect(elapsed >= .milliseconds(100), "retried after \(elapsed): the retry has no floor")
    }
}

/// Holds the first copy `OpenedFiles.copyItem` makes (an Update's snapshot) until `release()`; later ones pass.
final class CopyBlocker: @unchecked Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (entered: false, released: false))
    private let semaphore = DispatchSemaphore(value: 0)

    /// True once a copy waits here, or passed.
    var hasEntered: Bool { state.withLock { $0.entered } }

    func copy(_ source: URL, to destination: URL) throws {
        let mustWait = state.withLock { state in
            defer { state.entered = true }
            return !state.entered && !state.released
        }
        if mustWait { semaphore.wait() }
        try FileManager.default.copyItem(at: source, to: destination)
    }

    func release() {
        state.withLock { $0.released = true }
        semaphore.signal()
    }
}
