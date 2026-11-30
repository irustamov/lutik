import Testing
import Foundation
import os
@testable import Kernir
import KernirCore

/// `ArchiveModel`'s copies for opening in other apps: owned by the document until it closes,
/// reported when changed, and put back on Update.
@MainActor
struct OpenedFileModelTests {
    private static func file(_ path: String) -> ArchiveEntry {
        ArchiveEntry(path: path, isDirectory: false, size: 1, compressedSize: 1, modificationDate: nil)
    }

    private static func folder(_ path: String) -> ArchiveEntry {
        ArchiveEntry(path: path, isDirectory: true, size: nil, compressedSize: nil, modificationDate: nil)
    }

    private static let entries = [folder("docs"), file("docs/notes.txt"), file("readme.md")]

    /// Where this test's copies go: a folder of its own, so a test sees every copy made.
    private let copiesFolder = FileManager.default.temporaryDirectory
        .appendingPathComponent("OpenedFileModelTests-\(UUID().uuidString)", isDirectory: true)
    /// The user's own files this test adds, outside `copiesFolder`.
    private var ownFolder: URL {
        copiesFolder.deletingLastPathComponent().appendingPathComponent(copiesFolder.lastPathComponent + "-own")
    }

    private func makeModel(entries: [ArchiveEntry] = Self.entries, format: ArchiveFormat = .zip,
                           undoManager: UndoManager? = nil, openedFiles: OpenedFiles? = nil) -> ArchiveModel {
        ArchiveModel(reader: FakeReader(entries: entries, format: format), undoManager: undoManager,
                     openedFiles: openedFiles ?? OpenedFiles(in: copiesFolder))
    }

    /// Closes the copies, as the document does, and deletes the test's folder.
    private func close(_ model: ArchiveModel) {
        model.openedFiles.close()
        try? FileManager.default.removeItem(at: copiesFolder)
        try? FileManager.default.removeItem(at: ownFolder)
    }

    /// What is in the test's folder: one `Kernir-<UUID>` folder per copy still on disk.
    private func copyFolders() -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: copiesFolder.path)) ?? []
    }

    /// Changes the copy as another app's save would: new bytes and a later modification date.
    private func edit(_ url: URL, to contents: String) throws {
        try Data(contents.utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)],
                                              ofItemAtPath: url.path)
    }

    /// Changes `url` as another app's save would, `seconds` from now. Callable off the main actor.
    private nonisolated static func write(_ contents: String, to url: URL, later seconds: TimeInterval) throws {
        try Data(contents.utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(seconds)],
                                              ofItemAtPath: url.path)
    }

    /// Deletes folder "docs" and adds a file named "docs" in its place.
    private func replaceDocsWithAFile(in model: ArchiveModel) throws {
        try FileManager.default.createDirectory(at: ownFolder, withIntermediateDirectories: true)
        let docs = ownFolder.appendingPathComponent("docs")
        try Data("x".utf8).write(to: docs)
        model.remove(["docs"])
        model.add([docs], to: "")
    }

    @Test func copySurvivesSaveAndGoesOnClose() async throws {
        let model = makeModel()
        let url = try await model.copyForOpening("docs/notes.txt")
        #expect(url.lastPathComponent == "notes.txt")
        #expect(String(decoding: try Data(contentsOf: url), as: UTF8.self) == "docs/notes.txt")
        // Not the reader's cache, which a save drops.
        #expect(url != (try await model.localFileURL(for: "docs/notes.txt", purpose: .preview)))
        model.didSave(reader: FakeReader(entries: Self.entries))
        #expect(FileManager.default.fileExists(atPath: url.path))
        // The model's own temporary files go without it: the document owns the copies.
        model.removeTemporaryFiles()
        #expect(FileManager.default.fileExists(atPath: url.path))
        close(model)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(model.changedOpenedFiles().isEmpty)
    }

    /// Revert to Saved and a failed reopen after a save replace the model; the copies stay the
    /// document's, so a change is still offered back and the copy still goes on close.
    @Test func replacementModelKeepsTheCopies() async throws {
        let opened = OpenedFiles(in: copiesFolder)
        let first = makeModel(openedFiles: opened)
        let url = try await first.copyForOpening("docs/notes.txt")
        first.removeTemporaryFiles()
        let second = makeModel(openedFiles: opened)
        defer { close(second) }
        try edit(url, to: "edited")
        let changed = try #require(second.changedOpenedFiles().first)
        #expect(changed.url == url && changed.path == "docs/notes.txt")
        #expect(await second.update(from: changed))
        #expect(second.item(at: "docs/notes.txt")?.isPendingAddition == true)
        #expect(second.changedOpenedFiles().isEmpty)
    }

    @Test func removeTemporaryFilesKeepsOpenedCopies() async throws {
        let model = makeModel()
        defer { close(model) }
        let url = try await model.copyForOpening("readme.md")
        model.removeTemporaryFiles()
        #expect(FileManager.default.fileExists(atPath: url.path))
        try edit(url, to: "edited")
        #expect(model.changedOpenedFiles().map(\.url) == [url])
        model.openedFiles.close()
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(copyFolders().isEmpty)
        #expect(model.changedOpenedFiles().isEmpty)
    }

    /// The document closed while the open waited: the copy would outlive the close.
    @Test func copyAfterCloseIsNotMadeAndThrows() async throws {
        let model = makeModel()
        defer { close(model) }
        model.openedFiles.close()
        await #expect(throws: CancellationError.self) { try await model.copyForOpening("readme.md") }
        #expect(copyFolders().isEmpty)
        #expect(model.openedFiles.files.isEmpty)
    }

    /// `discard` is for a url `copy` returned: any other url, one no tracked folder holds, changes nothing.
    @Test func discardOfAnUntrackedUrlDoesNothing() async throws {
        let model = makeModel()
        defer { close(model) }
        let url = try await model.copyForOpening("readme.md")
        // A file in a folder of the same parent that no copy made, and one outside the copies' folder.
        let stranger = copiesFolder.appendingPathComponent("Kernir-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stranger, withIntermediateDirectories: true)
        let strangerFile = stranger.appendingPathComponent("x.txt")
        try Data("x".utf8).write(to: strangerFile)
        try FileManager.default.createDirectory(at: ownFolder, withIntermediateDirectories: true)
        let own = ownFolder.appendingPathComponent("own.txt")
        try Data("own".utf8).write(to: own)
        let before = model.openedFiles.files
        let folders = copyFolders()

        model.openedFiles.discard(strangerFile)
        model.openedFiles.discard(own)

        #expect(FileManager.default.fileExists(atPath: strangerFile.path))
        #expect(FileManager.default.fileExists(atPath: own.path))
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(model.openedFiles.files == before)
        #expect(copyFolders() == folders)
    }

    @Test func discardOfOneCopyKeepsTheOther() async throws {
        let model = makeModel()
        defer { close(model) }
        let first = try await model.copyForOpening("readme.md")
        let second = try await model.copyForOpening("docs/notes.txt")

        model.openedFiles.discard(first)

        #expect(!FileManager.default.fileExists(atPath: first.path))
        #expect(!FileManager.default.fileExists(atPath: first.deletingLastPathComponent().path))
        #expect(FileManager.default.fileExists(atPath: second.path))
        #expect(FileManager.default.fileExists(atPath: second.deletingLastPathComponent().path))
        #expect(model.openedFiles.files.map(\.url) == [second])
        #expect(copyFolders() == [second.deletingLastPathComponent().lastPathComponent])
    }

    /// A discarded copy's folder takes its kept new items (Don't Update) with it: none stays listed as kept.
    @Test func discardForgetsTheKeptNewItemsInTheFolder() async throws {
        let model = makeModel()
        defer { close(model) }
        let first = try await model.copyForOpening("readme.md")
        let second = try await model.copyForOpening("docs/notes.txt")
        for copy in [first, second] {
            try Data("new".utf8).write(to: copy.deletingLastPathComponent().appendingPathComponent("new.txt"))
        }
        for found in model.changedOpenedFiles() { model.markSeen(found) }
        func keptFolders() -> [String] {
            model.openedFiles.keptNewItems.map { $0.deletingLastPathComponent().lastPathComponent }.sorted()
        }
        let folders = [first, second].map { $0.deletingLastPathComponent().lastPathComponent }
        #expect(keptFolders() == folders.sorted())

        model.openedFiles.discard(first)

        #expect(keptFolders() == [folders[1]])
    }

    /// A model replacing this one (Revert to Saved) restores the saved path of each copy an unsaved rename
    /// moved; the discarded copy is gone and stays gone, the other is restored.
    @Test func adoptAfterDiscardRestoresNothingForTheDiscardedCopy() async throws {
        let model = makeModel()
        defer { close(model) }
        #expect(model.rename("readme.md", to: "intro.md") == .success("intro.md"))
        #expect(model.rename("docs", to: "papers") == .success("papers"))
        let discarded = try await model.copyForOpening("intro.md")
        let kept = try await model.copyForOpening("papers/notes.txt")
        #expect(model.openedFiles.files.map(\.path) == ["intro.md", "papers/notes.txt"])

        model.openedFiles.discard(discarded)
        let reverted = makeModel(openedFiles: model.openedFiles)
        defer { reverted.removeTemporaryFiles() }

        #expect(!FileManager.default.fileExists(atPath: discarded.path))
        #expect(model.openedFiles.files.map(\.url) == [kept])
        #expect(model.openedFiles.files.map(\.path) == ["docs/notes.txt"])
        #expect(copyFolders() == [kept.deletingLastPathComponent().lastPathComponent])
    }

    @Test func cancelledOpenMakesNoCopy() async throws {
        let model = makeModel()
        defer { close(model) }
        let task = Task { try await model.copyForOpening("readme.md") }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(copyFolders().isEmpty)
        #expect(model.openedFiles.files.isEmpty)
    }

    /// The copy runs off the main actor (a pending addition can be a big file on a slow volume);
    /// a close or cancel while it runs deletes it once it's done, and nothing is tracked.
    /// Time-limited: if the copy ran on the main actor, `gate.wait()` would hang, not fail.
    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func copyInterruptedWhileRunningIsDeletedAndThrows(byClose: Bool) async throws {
        let opened = OpenedFiles(in: copiesFolder)
        let started = AsyncStream<Bool>.makeStream()
        let gate = DispatchSemaphore(value: 0)
        opened.copyItem = { source, destination in
            started.continuation.yield(Thread.isMainThread)
            gate.wait()
            try FileManager.default.copyItem(at: source, to: destination)
        }
        let model = makeModel(openedFiles: opened)
        defer { close(model) }
        let task = Task { try await model.copyForOpening("readme.md") }
        var onMainThread: Bool?
        for await value in started.stream {
            onMainThread = value
            break
        }
        #expect(onMainThread == false)
        if byClose { opened.close() } else { task.cancel() }
        gate.signal()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(copyFolders().isEmpty)
        #expect(opened.files.isEmpty)
    }

    /// The copy, blocking file I/O (and a test's gate, which holds it), runs on a dispatch queue, not on a
    /// thread of Swift's cooperative pool (`*.cooperative` queues): a few held or slow copies can't starve
    /// the pool every other task, timers and `.timeLimit` included, runs on.
    @Test func copyRunsOffTheCooperativePool() async throws {
        let opened = OpenedFiles(in: copiesFolder)
        let label = OSAllocatedUnfairLock<String?>(initialState: nil)
        opened.copyItem = { source, destination in
            label.withLock { $0 = String(cString: __dispatch_queue_get_label(nil)) }
            try FileManager.default.copyItem(at: source, to: destination)
        }
        let model = makeModel(openedFiles: opened)
        defer { close(model) }
        _ = try await model.copyForOpening("readme.md")
        let queue = try #require(label.withLock { $0 })
        #expect(!queue.hasSuffix(".cooperative"), "copy ran on \(queue)")
    }

    /// A copy that fails leaves no folder behind and tracks nothing.
    @Test func failedCopyLeavesNothing() async throws {
        let opened = OpenedFiles(in: copiesFolder)
        opened.copyItem = { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        let model = makeModel(openedFiles: opened)
        defer { close(model) }
        await #expect(throws: CocoaError.self) { try await model.copyForOpening("readme.md") }
        #expect(copyFolders().isEmpty)
        #expect(opened.files.isEmpty)
    }

    @Test func eachOpenIsItsOwnCopy() async throws {
        let model = makeModel()
        defer { close(model) }
        let first = try await model.copyForOpening("readme.md")
        let second = try await model.copyForOpening("readme.md")
        #expect(first != second)
        #expect(first.lastPathComponent == "readme.md" && second.lastPathComponent == "readme.md")
    }

    @Test func folderIsNotOpenedAsACopy() async throws {
        let model = makeModel()
        defer { close(model) }
        await #expect(throws: (any Error).self) { try await model.copyForOpening("docs") }
    }

    @Test func onlyChangedCopiesAreReportedInOpeningOrder() async throws {
        let model = makeModel()
        defer { close(model) }
        let notes = try await model.copyForOpening("docs/notes.txt")
        let readme = try await model.copyForOpening("readme.md")
        let unchanged = try await model.copyForOpening("readme.md")
        #expect(model.changedOpenedFiles().isEmpty)
        try edit(readme, to: "new readme")
        try edit(notes, to: "new notes")
        #expect(model.changedOpenedFiles().map(\.url) == [notes, readme])
        #expect(model.changedOpenedFiles().map(\.path) == ["docs/notes.txt", "readme.md"])
        #expect(!model.changedOpenedFiles().map(\.url).contains(unchanged))
    }

    /// A same-size change with only a new date counts; so does a new size with the same date.
    @Test func sizeOrDateChangeCounts() async throws {
        let model = makeModel()
        defer { close(model) }
        let byDate = try await model.copyForOpening("readme.md")
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)],
                                              ofItemAtPath: byDate.path)
        let bySize = try await model.copyForOpening("docs/notes.txt")
        let date = try FileManager.default.attributesOfItem(atPath: bySize.path)[.modificationDate] as? Date
        try Data("much longer contents".utf8).write(to: bySize)
        try FileManager.default.setAttributes([.modificationDate: date as Any], ofItemAtPath: bySize.path)
        #expect(Set(model.changedOpenedFiles().map(\.url)) == [byDate, bySize])
    }

    @Test func deletedCopyIsNotReported() async throws {
        let model = makeModel()
        defer { close(model) }
        let url = try await model.copyForOpening("readme.md")
        try FileManager.default.removeItem(at: url)
        #expect(model.changedOpenedFiles().isEmpty)
    }

    /// Another app's Export or Save As into the copy's folder: offered as an addition beside the
    /// copy's item, never deleted on close without a question.
    @Test func fileSavedNextToTheCopyIsOfferedAsAnAddition() async throws {
        let model = makeModel()
        defer { close(model) }
        let url = try await model.copyForOpening("docs/notes.txt")
        let exported = url.deletingLastPathComponent().appendingPathComponent("notes.pdf")
        try Data("export".utf8).write(to: exported)
        let changed = model.changedOpenedFiles()
        #expect(changed.map(\.url) == [exported])
        #expect(changed.map(\.path) == ["docs/notes.pdf"])

        #expect(await model.update(from: try #require(changed.first)))
        #expect(model.item(at: "docs/notes.pdf")?.isPendingAddition == true)
        #expect(model.item(at: "docs/notes.txt")?.isPendingAddition == false)
        #expect(model.changedOpenedFiles().isEmpty)
        // Tracked from now on: a later change is offered again.
        try edit(exported, to: "export 2")
        #expect(model.changedOpenedFiles().map(\.url) == [exported])
    }

    /// A renamed copy is offered under its new name; the old name, gone, has nothing to update.
    @Test func renamedCopyIsOfferedUnderItsNewName() async throws {
        let model = makeModel()
        defer { close(model) }
        let url = try await model.copyForOpening("readme.md")
        let renamed = url.deletingLastPathComponent().appendingPathComponent("readme edited.md")
        try edit(url, to: "edited")
        try FileManager.default.moveItem(at: url, to: renamed)
        let changed = try #require(model.changedOpenedFiles().first)
        #expect(model.changedOpenedFiles().count == 1)
        #expect(changed.url == renamed && changed.path == "readme edited.md")
        // Don't Update: not offered again until it changes again.
        model.markSeen(changed)
        #expect(model.changedOpenedFiles().isEmpty)
        try edit(renamed, to: "edited again")
        #expect(model.changedOpenedFiles().map(\.url) == [renamed])
    }

    /// Probe: an export next to a copy at the archive's top level is offered, as a new item,
    /// and only the document's close deletes it.
    @Test func siblingSavedNextToTheCopyIsReportedNotDeleted() async throws {
        let model = makeModel()
        defer { close(model) }
        let url = try await model.copyForOpening("readme.md")
        let exported = url.deletingLastPathComponent().appendingPathComponent("readme.pdf")
        try Data("user's export".utf8).write(to: exported)
        let changed = try #require(model.changedOpenedFiles().first)
        #expect(changed.url == exported && changed.path == "readme.pdf")
        #expect(!model.openedFiles.isTracked(changed))
        model.removeTemporaryFiles()
        #expect(FileManager.default.fileExists(atPath: exported.path))
        #expect(model.changedOpenedFiles().map(\.url) == [exported])
    }

    /// Probe: a copy renamed after an edit is offered under its new name, and only the
    /// document's close deletes it.
    @Test func renamedCopyIsReportedNotDeleted() async throws {
        let model = makeModel()
        defer { close(model) }
        let url = try await model.copyForOpening("readme.md")
        let renamed = url.deletingLastPathComponent().appendingPathComponent("readme edited.md")
        try Data("edited".utf8).write(to: url)
        try FileManager.default.moveItem(at: url, to: renamed)
        #expect(model.changedOpenedFiles().map(\.url) == [renamed])
        model.removeTemporaryFiles()
        #expect(FileManager.default.fileExists(atPath: renamed.path))
        #expect(model.changedOpenedFiles().map(\.url) == [renamed])
    }

    /// Only items in the copies' own folders are taken on: anything else is never tracked.
    @Test func markSeenIgnoresAFileOutsideTheCopyFolders() async throws {
        let model = makeModel()
        defer { close(model) }
        _ = try await model.copyForOpening("readme.md")
        let outside = copiesFolder.appendingPathComponent("elsewhere.txt")
        try Data("x".utf8).write(to: outside)
        model.markSeen(OpenedFiles.File(path: "elsewhere.txt", url: outside, size: 1, modified: nil))
        #expect(model.openedFiles.files.map(\.path) == ["readme.md"])
    }

    /// Changed copies come first, in opening order; then each copy folder's new items, by name.
    @Test func changedCopiesComeBeforeNewItems() async throws {
        let model = makeModel()
        defer { close(model) }
        let notes = try await model.copyForOpening("docs/notes.txt")
        let readme = try await model.copyForOpening("readme.md")
        try Data("b".utf8).write(to: notes.deletingLastPathComponent().appendingPathComponent("b.txt"))
        try Data("a".utf8).write(to: notes.deletingLastPathComponent().appendingPathComponent("a.txt"))
        try edit(readme, to: "edited")
        #expect(model.changedOpenedFiles().map(\.path) == ["readme.md", "docs/a.txt", "docs/b.txt"])
        #expect(model.changedOpenedFiles().map { model.openedFiles.isTracked($0) } == [true, false, false])
    }

    /// Finder's .DS_Store (Show in Finder) and editors' hidden lock or swap files aren't offered.
    @Test func hiddenItemsNextToTheCopyAreNotOffered() async throws {
        let model = makeModel()
        defer { close(model) }
        let url = try await model.copyForOpening("readme.md")
        let folder = url.deletingLastPathComponent()
        try Data("x".utf8).write(to: folder.appendingPathComponent(".DS_Store"))
        try Data("x".utf8).write(to: folder.appendingPathComponent(".readme.md.swp"))
        var hidden = folder.appendingPathComponent("~$readme.md")
        try Data("x".utf8).write(to: hidden)
        var values = URLResourceValues()
        values.isHidden = true
        try hidden.setResourceValues(values)
        #expect(model.changedOpenedFiles().isEmpty)
    }

    /// A folder saved next to the copy (a package, say) is offered too, and goes in whole.
    @Test func folderSavedNextToTheCopyIsOffered() async throws {
        let model = makeModel()
        defer { close(model) }
        let url = try await model.copyForOpening("readme.md")
        let package = url.deletingLastPathComponent().appendingPathComponent("readme.rtfd", isDirectory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try Data("text".utf8).write(to: package.appendingPathComponent("TXT.rtf"))
        let changed = try #require(model.changedOpenedFiles().first)
        #expect(changed.path == "readme.rtfd")
        #expect(await model.update(from: changed))
        #expect(model.item(at: "readme.rtfd/TXT.rtf")?.isPendingAddition == true)
    }

    @Test func updatePutsTheChangedCopyInPlaceAndUndoes() async throws {
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        let model = makeModel(undoManager: undoManager)
        defer { close(model) }
        let url = try await model.copyForOpening("docs/notes.txt")
        try edit(url, to: "edited")
        let changed = try #require(model.changedOpenedFiles().first)

        undoManager.beginUndoGrouping()
        #expect(await model.update(from: changed))
        undoManager.endUndoGrouping()
        let item = try #require(model.item(at: "docs/notes.txt"))
        #expect(item.isPendingAddition)
        // A snapshot of the copy goes in, not the copy the other app still has open.
        let added = try await model.localFileURL(for: "docs/notes.txt", purpose: .preview)
        #expect(added != url && added.lastPathComponent == "notes.txt")
        #expect(String(decoding: try Data(contentsOf: added), as: UTF8.self) == "edited")
        #expect(model.changedOpenedFiles().isEmpty)
        #expect(undoManager.undoActionName == String(localized: "Update", table: "Shared"))

        undoManager.undo()
        #expect(model.item(at: "docs/notes.txt")?.isPendingAddition == false)
    }

    @Test func dontUpdateStopsReportingIt() async throws {
        let model = makeModel()
        defer { close(model) }
        let url = try await model.copyForOpening("readme.md")
        try edit(url, to: "edited")
        let changed = try #require(model.changedOpenedFiles().first)
        model.markSeen(changed)
        #expect(model.changedOpenedFiles().isEmpty)
        #expect(model.item(at: "readme.md")?.isPendingAddition == false)
        // A later change is reported again.
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(120)],
                                              ofItemAtPath: url.path)
        #expect(model.changedOpenedFiles().map(\.url) == [url])
    }

    @Test func updateDoesNothingToAReadOnlyArchive() async throws {
        let model = makeModel(format: .rar)
        defer { close(model) }
        let url = try await model.copyForOpening("readme.md")
        try edit(url, to: "edited")
        let changed = try #require(model.changedOpenedFiles().first)
        #expect(await model.update(from: changed) == false)
        #expect(model.item(at: "readme.md")?.isPendingAddition == false)
        #expect(model.changedOpenedFiles().map(\.url) == [url])
        #expect(copyFolders().count == 1)
    }

    /// The archive gets the bytes the user said Update to, not whatever the other app writes to
    /// the copy later; that later write is offered again.
    @Test func updateAddsASnapshotNotTheLiveCopy() async throws {
        let model = makeModel()
        defer { close(model) }
        let url = try await model.copyForOpening("readme.md")
        try edit(url, to: "edited")
        #expect(await model.update(from: try #require(model.changedOpenedFiles().first)))
        try Data("edited later, and longer".utf8).write(to: url)
        let added = try await model.localFileURL(for: "readme.md", purpose: .preview)
        #expect(String(decoding: try Data(contentsOf: added), as: UTF8.self) == "edited")
        // The snapshot's folder isn't a copy's: nothing in it is offered.
        #expect(model.changedOpenedFiles().map(\.url) == [url])
        #expect(copyFolders().count == 2)
        model.openedFiles.close()
        #expect(copyFolders().isEmpty)
    }

    /// The other app writes while the snapshot is cloned: it's cloned once more, and what that
    /// clone started from is what's seen.
    @Test func copyChangedDuringTheSnapshotIsClonedAgain() async throws {
        let model = makeModel()
        defer { close(model) }
        let url = try await model.copyForOpening("readme.md")
        try edit(url, to: "edited")
        let changed = try #require(model.changedOpenedFiles().first)
        let calls = Calls()
        model.openedFiles.copyItem = { source, destination in
            if calls.next() == 1 { try Self.write("saved meanwhile", to: source, later: 120) }
            try FileManager.default.copyItem(at: source, to: destination)
        }
        #expect(await model.update(from: changed))
        #expect(calls.count == 2)
        let added = try await model.localFileURL(for: "readme.md", purpose: .preview)
        #expect(String(decoding: try Data(contentsOf: added), as: UTF8.self) == "saved meanwhile")
        let seen = try #require(model.openedFiles.files.first)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect(seen.size == (attributes[.size] as? NSNumber)?.int64Value)
        #expect(seen.modified == attributes[.modificationDate] as? Date)
        #expect(model.changedOpenedFiles().isEmpty)
    }

    /// Still changing on the second clone: nothing goes in, the snapshot is deleted, and the copy
    /// is still offered.
    @Test func copyStillChangingAfterARetryIsNotUpdated() async throws {
        let model = makeModel()
        defer { close(model) }
        let url = try await model.copyForOpening("readme.md")
        try edit(url, to: "edited")
        let changed = try #require(model.changedOpenedFiles().first)
        let calls = Calls()
        model.openedFiles.copyItem = { source, destination in
            let call = calls.next()
            try Self.write("save \(call)", to: source, later: 120 * Double(call))
            try FileManager.default.copyItem(at: source, to: destination)
        }
        #expect(await model.update(from: changed) == false)
        #expect(calls.count == 2)
        #expect(model.item(at: "readme.md")?.isPendingAddition == false)
        #expect(model.changedOpenedFiles().map(\.url) == [url])
        #expect(copyFolders().count == 1)
    }

    /// Don't Update takes what the alert showed as seen; a save made while it was up is offered
    /// again.
    @Test func dontUpdateCoversOnlyWhatTheAlertShowed() async throws {
        let model = makeModel()
        defer { close(model) }
        let url = try await model.copyForOpening("readme.md")
        try edit(url, to: "edited")
        let shown = try #require(model.changedOpenedFiles().first)
        #expect(shown.size == 6)
        try Self.write("edited while the alert was up", to: url, later: 120)
        model.markSeen(shown)
        #expect(model.changedOpenedFiles().map(\.url) == [url])
        #expect(model.changedOpenedFiles().first?.size == 29)
    }

    /// Probe: an item the archive spells in NFD is replaced, not joined by an NFC twin.
    @Test func nfdNameUpdatesInPlace() async throws {
        let nfd = "cafe\u{301}.txt"
        let entries = [ArchiveEntry(path: nfd, isDirectory: false, size: 1, compressedSize: 1, modificationDate: nil)]
        let model = ArchiveModel(reader: FakeReader(entries: entries), undoManager: nil,
                                 openedFiles: OpenedFiles(in: copiesFolder))
        defer { close(model) }
        let url = try await model.copyForOpening(nfd)
        try edit(url, to: "edited")
        #expect(await model.update(from: try #require(model.changedOpenedFiles().first)))
        #expect(model.children(of: "").count == 1)
        #expect(model.changes.removedPaths.count == 1)
        #expect(model.changes.additions.count == 1)
    }

    /// A name behind a hidden "/" (a mark or ZWJ after it, a Prepend scalar before it) is snapshotted under its
    /// own name, right in its `Kernir-<UUID>` folder, not cloned into a subfolder named after its parent.
    @Test(arguments: [("a/\u{301}b", "a", "\u{301}b"), ("a/\u{200D}b", "a", "\u{200D}b"),
                      ("a\u{600}/b", "a\u{600}", "b")])
    func aNameBehindAHiddenSlashUpdates(_ path: String, _ folder: String, _ name: String) async throws {
        let model = makeModel(entries: [Self.folder(folder)])
        defer { close(model) }
        try FileManager.default.createDirectory(at: ownFolder, withIntermediateDirectories: true)
        let url = ownFolder.appendingPathComponent("own.txt")
        try Data("edited".utf8).write(to: url)
        #expect(await model.update(from: OpenedFiles.File(path: path, url: url, size: nil, modified: nil)))
        #expect(try #require(model.item(at: path)).isPendingAddition)
        let added = try await model.localFileURL(for: path, purpose: .preview)
        #expect(added.lastPathComponent.unicodeScalars.elementsEqual(name.unicodeScalars))
        #expect(added.deletingLastPathComponent().deletingLastPathComponent().path == copiesFolder.path)
        #expect(String(decoding: try Data(contentsOf: added), as: UTF8.self) == "edited")
    }

    /// A file now where the copy's archive folder was: nothing goes in, and it's still offered.
    @Test func updateRefusedByAFileAtTheFolderReturnsFalse() async throws {
        let model = makeModel()
        defer { close(model) }
        let url = try await model.copyForOpening("docs/notes.txt")
        try edit(url, to: "edited")
        try replaceDocsWithAFile(in: model)
        #expect(await model.update(from: try #require(model.changedOpenedFiles().first)) == false)
        #expect(model.item(at: "docs/notes.txt") == nil)
        #expect(model.changedOpenedFiles().map(\.url) == [url])
        #expect(copyFolders().count == 1)
    }

    @Test func updateOfAGoneCopyReturnsFalse() async throws {
        let model = makeModel()
        defer { close(model) }
        let url = try await model.copyForOpening("readme.md")
        try edit(url, to: "edited")
        let changed = try #require(model.changedOpenedFiles().first)
        try FileManager.default.removeItem(at: url)
        #expect(await model.update(from: changed) == false)
        #expect(model.item(at: "readme.md")?.isPendingAddition == false)
        #expect(copyFolders().count == 1)
    }

    /// The archive changes while the snapshot is made: closed, the update cancelled, or a file now
    /// where the item's folder was. Nothing goes in and, unless closed, the copy is still offered.
    /// A snapshot that was made and refused by `add` is deleted, not kept until the close.
    enum Interruption: CaseIterable { case close, cancel, fileAtTheFolder }

    @Test(.timeLimit(.minutes(1)), arguments: Interruption.allCases)
    func updateInterruptedDuringTheSnapshotReturnsFalse(by interruption: Interruption) async throws {
        let model = makeModel()
        defer { close(model) }
        let url = try await model.copyForOpening("docs/notes.txt")
        try edit(url, to: "edited")
        let changed = try #require(model.changedOpenedFiles().first)
        let started = AsyncStream<Void>.makeStream()
        let gate = DispatchSemaphore(value: 0)
        model.openedFiles.copyItem = { source, destination in
            started.continuation.yield()
            gate.wait()
            try FileManager.default.copyItem(at: source, to: destination)
        }
        let task = Task { await model.update(from: changed) }
        for await _ in started.stream { break }
        switch interruption {
        case .close: model.openedFiles.close()
        case .cancel: task.cancel()
        case .fileAtTheFolder: try replaceDocsWithAFile(in: model)
        }
        gate.signal()
        #expect(await task.value == false)
        #expect(model.item(at: "docs/notes.txt")?.isPendingAddition != true)
        #expect(model.changedOpenedFiles().map(\.url) == (interruption == .close ? [] : [url]))
        let folders: [Interruption: Int] = [.close: 0, .cancel: 1, .fileAtTheFolder: 1]
        #expect(copyFolders().count == folders[interruption])
    }

    /// A pending addition is the user's own file: opening hands out a copy, never the file itself.
    @Test func pendingAdditionIsCopiedNotHandedOut() async throws {
        let own = FileManager.default.temporaryDirectory
            .appendingPathComponent("OpenedFileModelTests-mine-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: own) }
        let mine = own.appendingPathComponent("mine.txt")
        try Data("mine".utf8).write(to: mine)
        let model = makeModel()
        defer { close(model) }
        model.add([mine], to: "")
        let url = try await model.copyForOpening("mine.txt")
        #expect(url != mine)
        #expect(String(decoding: try Data(contentsOf: url), as: UTF8.self) == "mine")
    }

    // MARK: - Added, not yet saved files

    /// The user's own file `name` with `contents` in `ownFolder`, dated an hour ago.
    private func datedOwnFile(_ name: String, _ contents: String) throws -> URL {
        let url = ownFolder.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.write(contents, to: url, later: -3600)
        return url
    }

    private func modificationDate(of url: URL) throws -> Date? {
        try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
    }

    private func text(at url: URL) throws -> String {
        String(decoding: try Data(contentsOf: url), as: UTF8.self)
    }

    /// The tracked copy at `url`, as it was last seen or put in.
    private func tracked(_ url: URL, in model: ArchiveModel) throws -> OpenedFiles.File {
        try #require(model.openedFiles.files.first(where: { $0.url == url }))
    }

    /// A model of a new ZIP archive whose undo manager makes a step only per group opened by hand (or per
    /// watched Update, which opens its own), with the user's file `mine.txt` added as one step "Add".
    private func modelWithAnAddedFile() throws -> (ArchiveModel, UndoManager, mine: URL) {
        let mine = try datedOwnFile("mine.txt", "mine")
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        let model = ArchiveModel(newArchiveFormat: .zip, undoManager: undoManager,
                                 openedFiles: OpenedFiles(in: copiesFolder))
        undoManager.beginUndoGrouping()
        model.add([mine], to: "")
        undoManager.endUndoGrouping()
        return (model, undoManager, mine)
    }

    /// Writes `model`'s changes as a new ZIP archive in `ownFolder` and adopts it, as ⌘S does. The written archive.
    private func save(_ model: ArchiveModel) async throws -> any ArchiveReading {
        let archive = ownFolder.appendingPathComponent("saved-\(UUID().uuidString).zip")
        try await ArchiveWriter.write(source: nil, changes: model.saveChanges(as: .zip), format: .zip, to: archive)
        let reader = try await Archive.open(at: archive)
        model.didSave(reader: reader)
        return reader
    }

    /// An added file opens as a copy of its own in the opened files' folder, watched like any other copy.
    @Test func addedFileOpensAsACopyInTheCopiesFolder() async throws {
        let (model, _, mine) = try modelWithAnAddedFile()
        defer { close(model) }
        let url = try await model.copyForOpening("mine.txt")
        #expect(url != mine && url.lastPathComponent == "mine.txt")
        let folder = url.deletingLastPathComponent()
        #expect(folder.lastPathComponent.hasPrefix("Kernir-"))
        #expect(folder.deletingLastPathComponent().path == copiesFolder.path)
        #expect(try text(at: url) == "mine")
        await model.openedFiles.watch(url, debounce: .seconds(3600)) { _ in false }
        #expect(model.openedFiles.isWatched(url))
    }

    /// An edit of an added file's copy is one step "Update “mine.txt”" that adds a snapshot in place of the
    /// user's file: the user's file keeps its bytes and date, and the save writes the edited bytes.
    @Test func editOfAnAddedFilesCopyIsOneUpdateAndLeavesTheUsersFile() async throws {
        let (model, undoManager, mine) = try modelWithAnAddedFile()
        defer { close(model) }
        let dated = try modificationDate(of: mine)
        let url = try await model.copyForOpening("mine.txt")
        try edit(url, to: "edited")

        #expect(await model.applyWatchedChange(try tracked(url, in: model)))
        #expect(undoManager.undoActionName == "Update “mine.txt”")
        #expect(model.item(at: "mine.txt")?.isPendingAddition == true)
        let source = try await model.localFileURL(for: "mine.txt", purpose: .preview)
        #expect(source != mine && source != url)
        #expect(try text(at: source) == "edited")
        #expect(model.changes.additions.map(\.sourceURL) == [source])
        #expect(model.changedOpenedFiles().isEmpty)
        #expect(try text(at: mine) == "mine")
        #expect(try modificationDate(of: mine) == dated)

        let reader = try await save(model)
        let written = try await reader.extractToTemporaryFile("mine.txt")
        #expect(try text(at: written) == "edited")
        #expect(try text(at: mine) == "mine")
        #expect(try modificationDate(of: mine) == dated)
    }

    /// Undo of the Update gives the added file its own source back; the copy still stands for it, so its next
    /// change goes in again, unasked.
    @Test func undoOfAnAddedFilesUpdateGivesItsSourceBack() async throws {
        let (model, undoManager, mine) = try modelWithAnAddedFile()
        defer { close(model) }
        let url = try await model.copyForOpening("mine.txt")
        try edit(url, to: "edited")
        #expect(await model.applyWatchedChange(try tracked(url, in: model)))

        undoManager.undo()
        #expect(undoManager.undoActionName == String(localized: "Add", table: "Shared"))
        #expect(model.item(at: "mine.txt")?.isPendingAddition == true)
        #expect(try await model.localFileURL(for: "mine.txt", purpose: .preview) == mine)
        #expect(model.changes.additions.map(\.sourceURL) == [mine])
        #expect(!model.wouldReplace(try tracked(url, in: model)))

        try Self.write("edited again", to: url, later: 120)
        #expect(await model.applyWatchedChange(try tracked(url, in: model)))
        #expect(try await contents(of: "mine.txt", in: model) == "edited again")
        #expect(try text(at: mine) == "mine")
    }

    /// A file of an added folder opens as a copy too; its edit replaces only that file, and the save writes it
    /// with the folder's other files, never touching the user's folder.
    @Test func editOfAFileInAnAddedFolderReplacesOnlyThatFile() async throws {
        let edited = try datedOwnFile("pics/a.txt", "a")
        _ = try datedOwnFile("pics/b.txt", "b")
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        let model = ArchiveModel(newArchiveFormat: .zip, undoManager: undoManager,
                                 openedFiles: OpenedFiles(in: copiesFolder))
        defer { close(model) }
        undoManager.beginUndoGrouping()
        model.add([ownFolder.appendingPathComponent("pics", isDirectory: true)], to: "")
        undoManager.endUndoGrouping()
        let url = try await model.copyForOpening("pics/a.txt")
        #expect(url != edited)
        try edit(url, to: "edited")

        #expect(await model.applyWatchedChange(try tracked(url, in: model)))
        #expect(undoManager.undoActionName == "Update “a.txt”")
        #expect(try await contents(of: "pics/a.txt", in: model) == "edited")
        #expect(try await contents(of: "pics/b.txt", in: model) == "b")
        #expect(try text(at: edited) == "a")

        let reader = try await save(model)
        let writtenA = try await reader.extractToTemporaryFile("pics/a.txt")
        let writtenB = try await reader.extractToTemporaryFile("pics/b.txt")
        #expect(try text(at: writtenA) == "edited")
        #expect(try text(at: writtenB) == "b")
        #expect(try text(at: edited) == "a")
    }

    /// Saved, the added file is an entry of the archive: the copy now stands for that entry (re-bound by the
    /// save), so its next change updates the saved entry, as one step, and undo brings the saved bytes back.
    @Test func editAfterTheAddedFileWasSavedUpdatesTheSavedEntry() async throws {
        let (model, undoManager, mine) = try modelWithAnAddedFile()
        defer { close(model) }
        let url = try await model.copyForOpening("mine.txt")
        _ = try await save(model)
        #expect(model.item(at: "mine.txt")?.isPendingAddition == false)

        try edit(url, to: "edited after the save")
        #expect(await model.applyWatchedChange(try tracked(url, in: model)))
        #expect(undoManager.undoActionName == "Update “mine.txt”")
        #expect(model.item(at: "mine.txt")?.isPendingAddition == true)
        #expect(try await contents(of: "mine.txt", in: model) == "edited after the save")
        #expect(try text(at: mine) == "mine")

        undoManager.undo()
        #expect(model.item(at: "mine.txt")?.isPendingAddition == false)
        #expect(try await contents(of: "mine.txt", in: model) == "mine")
    }

    /// Additions need a writable archive: a read-only one (RAR) takes none, so an added file never meets the
    /// changes held for Save As.
    @Test func readOnlyArchiveTakesNoAddedFile() async throws {
        let mine = try datedOwnFile("mine.txt", "mine")
        let model = makeModel(format: .rar)
        defer { close(model) }
        model.add([mine], to: "")
        #expect(model.item(at: "mine.txt") == nil)
        await #expect(throws: ArchiveError.self) { _ = try await model.copyForOpening("mine.txt") }
    }

    // MARK: - Changes held for Save As

    /// A held copy saved again with the same bytes (a touch, an autosave) keeps the held change's date for the
    /// latest-wins compare: a change of another copy of the item dated after that change, but before the touch,
    /// still replaces it (edit +60 s, second copy's change +1800 s, touch +3600 s), and the superseded first copy
    /// counts as seen. An earlier-dated change of the second copy (+30 s) still loses to the held one.
    @Test func touchOfAHeldCopyKeepsTheHeldChangesDate() async throws {
        let model = makeModel(format: .rar)
        defer { close(model) }
        let first = try await model.copyForOpening("readme.md")
        let second = try await model.copyForOpening("readme.md")
        // Watched, for the digests; never quiet long enough to apply anything by itself.
        for url in [first, second] {
            await model.openedFiles.watch(url, debounce: .seconds(3600)) { _ in false }
        }
        try Self.write("first edit", to: first, later: 60)
        #expect(await model.holdWatchedChange(try tracked(first, in: model)) == .held)
        try Self.write("first edit", to: first, later: 3600)
        #expect(await model.holdWatchedChange(try tracked(first, in: model)) == .held)
        #expect(model.heldUpdates.map(\.copy) == [first])

        // A change of the second copy dated before the held change (+30 s) still loses: the +30 s step proves the
        // held date wasn't dropped. The +1800 s step below is what proves the touch didn't move it to +3600 s.
        try Self.write("second early edit", to: second, later: 30)
        #expect(await model.holdWatchedChange(try tracked(second, in: model)) == .notHeld)
        #expect(model.heldUpdates.map(\.copy) == [first])
        try Self.write("second edit", to: second, later: 1800)
        #expect(await model.holdWatchedChange(try tracked(second, in: model)) == .held)
        #expect(model.heldUpdates.map(\.copy) == [second])
        // The superseded first copy counts as seen at its touched state: only the second is left unseen.
        #expect(model.changedOpenedFiles().map(\.url) == [second])
    }

    // MARK: - Names already in the archive

    private static let photos = [file("photo.png"), file("photo.jpg")]

    /// Opens photo.png and saves "photo.jpg" next to the copy, as Preview's File > Export would.
    private func exportNamedLikeASibling(in model: ArchiveModel) async throws -> OpenedFiles.File {
        let url = try await model.copyForOpening("photo.png")
        try Data("exported".utf8).write(to: url.deletingLastPathComponent().appendingPathComponent("photo.jpg"))
        let changed = model.changedOpenedFiles()
        try #require(changed.count == 1)
        return changed[0]
    }

    private func contents(of path: String, in model: ArchiveModel) async throws -> String {
        String(decoding: try Data(contentsOf: try await model.localFileURL(for: path, purpose: .preview)), as: UTF8.self)
    }

    /// Probe: a new item named like a different archive item never replaces it unasked.
    @Test func newItemNamedLikeAnItemIsntPutInUnasked() async throws {
        let model = makeModel(entries: Self.photos)
        defer { close(model) }
        let export = try await exportNamedLikeASibling(in: model)
        #expect(export.path == "photo.jpg" && !model.openedFiles.isTracked(export))
        #expect(model.wouldReplace(export))
        #expect(await model.update(from: export) == false)
        #expect(model.item(at: "photo.jpg")?.isPendingAddition == false)
        #expect(model.changes.removedPaths.isEmpty)
        #expect(model.changedOpenedFiles() == [export])
    }

    /// Keep Both puts it in under the next free Finder-style name. From then on it is that item,
    /// so a later change updates "photo 3.jpg" without asking, and never the original.
    @Test func keepBothPutsItInUnderAFreeName() async throws {
        let model = makeModel(entries: Self.photos + [Self.file("photo 2.jpg")])
        defer { close(model) }
        let export = try await exportNamedLikeASibling(in: model)
        #expect(await model.update(from: export, ifNameIsTaken: .keepBoth))
        #expect(model.item(at: "photo 3.jpg")?.isPendingAddition == true)
        #expect(model.item(at: "photo.jpg")?.isPendingAddition == false)
        #expect(model.item(at: "photo 2.jpg")?.isPendingAddition == false)
        #expect(model.changes.removedPaths.isEmpty)
        #expect(try await contents(of: "photo 3.jpg", in: model) == "exported")
        #expect(model.changedOpenedFiles().isEmpty)

        try edit(export.url, to: "exported again")
        let again = try #require(model.changedOpenedFiles().first)
        #expect(again.path == "photo 3.jpg" && !model.wouldReplace(again))
        #expect(await model.update(from: again))
        #expect(try await contents(of: "photo 3.jpg", in: model) == "exported again")
        #expect(model.item(at: "photo.jpg")?.isPendingAddition == false)
        #expect(model.item(at: "photo 4.jpg") == nil)
    }

    /// Replace is the user's choice; the item is then the archive's "photo.jpg", and a later
    /// change updates it without asking again.
    @Test func replaceIsAChoiceThenTheItemIsThatItem() async throws {
        let model = makeModel(entries: Self.photos)
        defer { close(model) }
        let export = try await exportNamedLikeASibling(in: model)
        #expect(await model.update(from: export, ifNameIsTaken: .replace))
        #expect(model.item(at: "photo.jpg")?.isPendingAddition == true)
        #expect(model.item(at: "photo 2.jpg") == nil)
        #expect(try await contents(of: "photo.jpg", in: model) == "exported")
        try edit(export.url, to: "exported again")
        let again = try #require(model.changedOpenedFiles().first)
        #expect(!model.wouldReplace(again))
        #expect(await model.update(from: again))
        #expect(try await contents(of: "photo.jpg", in: model) == "exported again")
    }

    /// Don't Update only marks it seen: when it changes again, putting it in still takes a choice.
    @Test func dontUpdateStillAsksNextTime() async throws {
        let model = makeModel(entries: Self.photos)
        defer { close(model) }
        let export = try await exportNamedLikeASibling(in: model)
        model.markSeen(export)
        #expect(model.openedFiles.isTracked(export))
        try edit(export.url, to: "exported again")
        let again = try #require(model.changedOpenedFiles().first)
        #expect(model.wouldReplace(again))
        #expect(await model.update(from: again) == false)
        #expect(model.changes.removedPaths.isEmpty)
    }

    /// A copy renamed to a sibling's name is a new item named like that sibling.
    @Test func copyRenamedToASiblingsNameIsntPutInUnasked() async throws {
        let model = makeModel(entries: Self.photos)
        defer { close(model) }
        let url = try await model.copyForOpening("photo.png")
        try FileManager.default.moveItem(at: url, to: url.deletingLastPathComponent().appendingPathComponent("photo.jpg"))
        let renamed = try #require(model.changedOpenedFiles().first)
        #expect(model.wouldReplace(renamed))
        #expect(await model.update(from: renamed) == false)
        #expect(model.changes.removedPaths.isEmpty)
    }

    /// A copy goes back over its own item, and a new item with a free name goes in, unasked.
    @Test func ownItemAndAFreeNameNeedNoChoice() async throws {
        let model = makeModel(entries: Self.photos)
        defer { close(model) }
        let url = try await model.copyForOpening("photo.png")
        try edit(url, to: "edited")
        try Data("pdf".utf8).write(to: url.deletingLastPathComponent().appendingPathComponent("photo.pdf"))
        let changed = model.changedOpenedFiles()
        #expect(changed.map(\.path) == ["photo.png", "photo.pdf"])
        #expect(!changed.contains { model.wouldReplace($0) })
        for file in changed { #expect(await model.update(from: file)) }
        #expect(model.item(at: "photo.png")?.isPendingAddition == true)
        #expect(model.item(at: "photo.pdf")?.isPendingAddition == true)
        #expect(model.item(at: "photo.jpg")?.isPendingAddition == false)
    }

    /// The archive can take the name while the snapshot is made (the user adds a file of that
    /// name): then nothing goes in, the user's file stays, and the item is still offered.
    @Test(.timeLimit(.minutes(1)), arguments: [
        (UpdateConflictResolution?.none, "photo.pdf", "photo.pdf"),
        (UpdateConflictResolution?.some(.keepBoth), "photo.jpg", "photo 2.jpg"),
    ])
    func nameTakenDuringTheSnapshotIsntReplaced(choice: UpdateConflictResolution?, saved: String,
                                                takenMeanwhile: String) async throws {
        let opened = OpenedFiles(in: copiesFolder)
        let model = makeModel(entries: Self.photos, openedFiles: opened)
        defer { close(model) }
        let url = try await model.copyForOpening("photo.png")
        try Data("saved".utf8).write(to: url.deletingLastPathComponent().appendingPathComponent(saved))
        let file = try #require(model.changedOpenedFiles().first)
        #expect(file.path == saved)
        let started = AsyncStream<Void>.makeStream()
        let gate = DispatchSemaphore(value: 0)
        opened.copyItem = { source, destination in
            started.continuation.yield()
            gate.wait()
            try FileManager.default.copyItem(at: source, to: destination)
        }
        let update = Task { await model.update(from: file, ifNameIsTaken: choice) }
        for await _ in started.stream { break }
        try FileManager.default.createDirectory(at: ownFolder, withIntermediateDirectories: true)
        let mine = ownFolder.appendingPathComponent(takenMeanwhile)
        try Data("mine".utf8).write(to: mine)
        model.add([mine], to: "")
        gate.signal()
        #expect(await update.value == false)
        #expect(try await contents(of: takenMeanwhile, in: model) == "mine")
        #expect(model.changes.removedPaths.isEmpty)
        #expect(model.changedOpenedFiles().map(\.path) == [saved])
    }

    // MARK: - The item at the path is its own

    /// The user's own file, outside the copies' folders.
    private func ownFile(_ name: String, _ contents: String = "mine") throws -> URL {
        try FileManager.default.createDirectory(at: ownFolder, withIntermediateDirectories: true)
        let url = ownFolder.appendingPathComponent(name)
        try Data(contents.utf8).write(to: url)
        return url
    }

    /// Keep Both put "photo 2.jpg" in, then the Update was undone and the user added their own
    /// "photo 2.jpg": a later change of the export takes a choice, and the user's file stays.
    @Test func keptBothItemDoesntReplaceTheUsersFileAfterUndo() async throws {
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        let model = makeModel(entries: Self.photos, undoManager: undoManager)
        defer { close(model) }
        let export = try await exportNamedLikeASibling(in: model)
        undoManager.beginUndoGrouping()
        #expect(await model.update(from: export, ifNameIsTaken: .keepBoth))
        undoManager.endUndoGrouping()
        undoManager.undo()
        #expect(model.item(at: "photo 2.jpg") == nil)
        let mine = try ownFile("photo 2.jpg")
        undoManager.beginUndoGrouping()
        model.add([mine], to: "")
        undoManager.endUndoGrouping()

        try edit(export.url, to: "exported again")
        let again = try #require(model.changedOpenedFiles().first)
        #expect(again.path == "photo 2.jpg")
        #expect(model.wouldReplace(again))
        undoManager.beginUndoGrouping()
        #expect(await model.update(from: again) == false)
        undoManager.endUndoGrouping()
        #expect(try await model.localFileURL(for: "photo 2.jpg", purpose: .preview) == mine)
        #expect(model.changes.removedPaths.isEmpty)
    }

    /// Keep Both took "photo 2.jpg" because the user had deleted the saved one; Revert to Saved
    /// (a new model on the same copies) brings it back. A later change of the export takes a choice.
    @Test func keptBothItemDoesntReplaceASavedItemAfterRevert() async throws {
        let saved = Self.photos + [Self.file("photo 2.jpg")]
        let model = makeModel(entries: saved)
        defer { close(model) }
        model.remove(["photo 2.jpg"])
        let export = try await exportNamedLikeASibling(in: model)
        #expect(await model.update(from: export, ifNameIsTaken: .keepBoth))
        #expect(model.item(at: "photo 2.jpg")?.isPendingAddition == true)
        let reverted = makeModel(entries: saved, openedFiles: model.openedFiles)

        try edit(export.url, to: "exported again")
        let again = try #require(reverted.changedOpenedFiles().first)
        #expect(again.path == "photo 2.jpg")
        #expect(reverted.wouldReplace(again))
        #expect(await reverted.update(from: again) == false)
        #expect(reverted.item(at: "photo 2.jpg")?.isPendingAddition == false)
        #expect(reverted.changes.removedPaths.isEmpty)
    }

    /// The copy's item was deleted and a folder of that name added: the copy is no longer that
    /// item, so putting it back takes a choice, and the folder stays.
    @Test func copyDoesntReplaceAFolderThatTookItsPath() async throws {
        let model = makeModel(entries: [Self.file("notes")])
        defer { close(model) }
        let url = try await model.copyForOpening("notes")
        model.remove(["notes"])
        let folder = ownFolder.appendingPathComponent("notes", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: folder.appendingPathComponent("keep.txt"))
        model.add([folder], to: "")

        try edit(url, to: "edited")
        let changed = try #require(model.changedOpenedFiles().first)
        #expect(changed.path == "notes")
        #expect(model.wouldReplace(changed))
        #expect(await model.update(from: changed) == false)
        #expect(model.item(at: "notes")?.isDirectory == true)
        #expect(model.item(at: "notes/keep.txt")?.isPendingAddition == true)
    }

    /// The copy's item was deleted and a file added into a new folder of that name: that folder
    /// is no item of the copy's either.
    @Test func copyDoesntReplaceAFolderMadeForAnAddition() async throws {
        let model = makeModel(entries: [Self.file("notes")])
        defer { close(model) }
        let url = try await model.copyForOpening("notes")
        model.remove(["notes"])
        model.add([try ownFile("keep.txt")], to: "notes")
        #expect(model.item(at: "notes")?.isDirectory == true)

        try edit(url, to: "edited")
        let changed = try #require(model.changedOpenedFiles().first)
        #expect(model.wouldReplace(changed))
        #expect(await model.update(from: changed) == false)
        #expect(model.item(at: "notes/keep.txt")?.isPendingAddition == true)
    }

    /// The copy's item was deleted and nothing took its name: the copy simply goes back in.
    @Test func copyOfAGoneItemGoesInUnasked() async throws {
        let model = makeModel()
        defer { close(model) }
        let url = try await model.copyForOpening("readme.md")
        model.remove(["readme.md"])
        try edit(url, to: "edited")
        let changed = try #require(model.changedOpenedFiles().first)
        #expect(!model.wouldReplace(changed))
        #expect(await model.update(from: changed))
        #expect(try await contents(of: "readme.md", in: model) == "edited")
    }

    /// A save keeps what an Update put in as that item: later changes go in without asking.
    @Test func updatedItemsNeedNoChoiceAfterASave() async throws {
        let model = makeModel(entries: Self.photos)
        defer { close(model) }
        let export = try await exportNamedLikeASibling(in: model)
        let copy = try #require(model.openedFiles.files.first)
        try edit(copy.url, to: "edited")
        let changed = model.changedOpenedFiles()
        #expect(changed.map(\.path) == ["photo.png", "photo.jpg"])
        #expect(await model.update(from: changed[0]))
        #expect(await model.update(from: changed[1], ifNameIsTaken: .keepBoth))
        model.didSave(reader: FakeReader(entries: Self.photos + [Self.file("photo 2.jpg")]))

        try edit(copy.url, to: "edited again")
        try edit(export.url, to: "exported again")
        let again = model.changedOpenedFiles()
        #expect(again.map(\.path) == ["photo.png", "photo 2.jpg"])
        #expect(!again.contains { model.wouldReplace($0) })
        for file in again { #expect(await model.update(from: file)) }
        #expect(try await contents(of: "photo.png", in: model) == "edited again")
        #expect(try await contents(of: "photo 2.jpg", in: model) == "exported again")
        #expect(model.changes.removedPaths == ["photo.png", "photo 2.jpg"])
        #expect(model.item(at: "photo.jpg")?.isPendingAddition == false)
    }

    /// A save of a different item at the copy's path doesn't make it the copy's item.
    @Test func copyOfAnItemReplacedBeforeASaveIsAsked() async throws {
        let model = makeModel(entries: [Self.file("notes")])
        defer { close(model) }
        let url = try await model.copyForOpening("notes")
        model.remove(["notes"])
        model.add([try ownFile("notes")], to: "")
        model.didSave(reader: FakeReader(entries: [Self.file("notes")]))

        try edit(url, to: "edited")
        let changed = try #require(model.changedOpenedFiles().first)
        #expect(model.wouldReplace(changed))
        #expect(await model.update(from: changed) == false)
        #expect(model.item(at: "notes")?.isPendingAddition == false)
    }

    /// Don't Update, then Keep Both: from then on it is "photo 2.jpg", and later changes go
    /// there without asking (`markSeen` keeps the whole record).
    @Test func dontUpdateThenKeepBothTakesTheNewName() async throws {
        let model = makeModel(entries: Self.photos)
        defer { close(model) }
        let export = try await exportNamedLikeASibling(in: model)
        model.markSeen(export)
        try edit(export.url, to: "exported again")
        let again = try #require(model.changedOpenedFiles().first)
        #expect(await model.update(from: again, ifNameIsTaken: .keepBoth))

        try edit(export.url, to: "third")
        let third = try #require(model.changedOpenedFiles().first)
        #expect(third.path == "photo 2.jpg")
        #expect(!model.wouldReplace(third))
        #expect(await model.update(from: third))
        #expect(try await contents(of: "photo 2.jpg", in: model) == "third")
        #expect(model.item(at: "photo.jpg")?.isPendingAddition == false)
    }

    /// Update, then Undo: the copy's own item is back, and a later change goes in over it unasked.
    @Test func undoneUpdateLeavesTheCopysOwnItem() async throws {
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        let model = makeModel(undoManager: undoManager)
        defer { close(model) }
        let url = try await model.copyForOpening("readme.md")
        try edit(url, to: "edited")
        let changed = try #require(model.changedOpenedFiles().first)
        undoManager.beginUndoGrouping()
        #expect(await model.update(from: changed))
        undoManager.endUndoGrouping()
        undoManager.undo()
        #expect(model.item(at: "readme.md")?.isPendingAddition == false)

        try edit(url, to: "edited again")
        let again = try #require(model.changedOpenedFiles().first)
        #expect(!model.wouldReplace(again))
        undoManager.beginUndoGrouping()
        #expect(await model.update(from: again))
        undoManager.endUndoGrouping()
        #expect(try await contents(of: "readme.md", in: model) == "edited again")
    }

    // MARK: - A saved item is the one the copy was made from

    private static func file(_ path: String, size: Int64, modified: Date? = nil) -> ArchiveEntry {
        ArchiveEntry(path: path, isDirectory: false, size: size, compressedSize: size, modificationDate: modified)
    }

    /// Another app rewrote the archive, then Revert to Saved: the copy's item at that path is now
    /// a different one, so putting the copy back takes a choice.
    @Test func copyOfAnItemFromADifferentSavedArchiveIsAsked() async throws {
        let model = makeModel(entries: [Self.file("notes", size: 1)])
        defer { close(model) }
        let url = try await model.copyForOpening("notes")
        let reverted = makeModel(entries: [Self.file("notes", size: 2)], openedFiles: model.openedFiles)

        try edit(url, to: "edited")
        let changed = try #require(reverted.changedOpenedFiles().first)
        #expect(reverted.wouldReplace(changed))
        #expect(await reverted.update(from: changed) == false)
        #expect(reverted.item(at: "notes")?.isPendingAddition == false)
        #expect(reverted.changes.removedPaths.isEmpty)
    }

    /// Revert to Saved of an archive nobody else changed: the copy's item is still its own.
    @Test func copyAfterARevertOfTheSameArchiveGoesInUnasked() async throws {
        let entries = [Self.file("notes", size: 1, modified: Date(timeIntervalSince1970: 1_000))]
        let model = makeModel(entries: entries)
        defer { close(model) }
        let url = try await model.copyForOpening("notes")
        let reverted = makeModel(entries: entries, openedFiles: model.openedFiles)

        try edit(url, to: "edited")
        let changed = try #require(reverted.changedOpenedFiles().first)
        #expect(!reverted.wouldReplace(changed))
        #expect(await reverted.update(from: changed))
        #expect(try await contents(of: "notes", in: reverted) == "edited")
    }

    /// A save writes the updated item anew (new size, new date): it is still the copy's item.
    @Test func savedUpdateStaysTheCopysItemWithItsNewMetadata() async throws {
        let model = makeModel(entries: [Self.file("notes", size: 1)])
        defer { close(model) }
        let url = try await model.copyForOpening("notes")
        try edit(url, to: "edited")
        #expect(await model.update(from: try #require(model.changedOpenedFiles().first)))
        model.didSave(reader: FakeReader(entries: [Self.file("notes", size: 6, modified: Date())]))

        try edit(url, to: "edited again")
        let again = try #require(model.changedOpenedFiles().first)
        #expect(!model.wouldReplace(again))
        #expect(await model.update(from: again))
    }

    /// While a big copy is still being made, the user deletes the item, adds their own file of
    /// that name and saves: the copy finished after the save stands for no item, so putting it
    /// back takes a choice and the user's file stays.
    @Test(.timeLimit(.minutes(1)))
    func saveDuringTheCopyThatReplacedTheItemIsAsked() async throws {
        let model = makeModel(entries: [Self.file("notes", size: 1)])
        defer { close(model) }
        let started = AsyncStream<Void>.makeStream()
        let gate = DispatchSemaphore(value: 0)
        model.openedFiles.copyItem = { source, destination in
            started.continuation.yield()
            gate.wait()
            try FileManager.default.copyItem(at: source, to: destination)
        }
        let mine = try ownFile("notes")
        let task = Task { try await model.copyForOpening("notes") }
        for await _ in started.stream { break }
        model.remove(["notes"])
        model.add([mine], to: "")
        // The saved archive's "notes" is the user's file, with the same metadata as the old one.
        model.didSave(reader: FakeReader(entries: [Self.file("notes", size: 1)]))
        gate.signal()
        let url = try await task.value
        model.openedFiles.copyItem = { try FileManager.default.copyItem(at: $0, to: $1) }

        try edit(url, to: "edited")
        let changed = try #require(model.changedOpenedFiles().first)
        #expect(model.wouldReplace(changed))
        #expect(await model.update(from: changed) == false)
        #expect(model.item(at: "notes")?.isPendingAddition == false)
    }

    /// Another app rewrote the archive with an item of the same size but a later date, then Revert
    /// to Saved: a different item, so putting the copy back takes a choice.
    @Test func copyOfAnItemWithTheSameSizeAndALaterDateIsAsked() async throws {
        let model = makeModel(entries: [Self.file("notes", size: 5, modified: Date(timeIntervalSince1970: 1_000))])
        defer { close(model) }
        let url = try await model.copyForOpening("notes")
        let reverted = makeModel(entries: [Self.file("notes", size: 5, modified: Date(timeIntervalSince1970: 1_002))],
                                 openedFiles: model.openedFiles)

        try edit(url, to: "edited")
        let changed = try #require(reverted.changedOpenedFiles().first)
        #expect(reverted.wouldReplace(changed))
        #expect(await reverted.update(from: changed) == false)
        #expect(reverted.changes.removedPaths.isEmpty)
    }

    /// Revert to an archive that has a folder at the copy's path, of the same size and date as the
    /// file was: a different item, so putting the copy back takes a choice and the folder stays.
    @Test func copyOfAFileWhereTheSavedArchiveHasAFolderIsAsked() async throws {
        let date = Date(timeIntervalSince1970: 1_000)
        let model = makeModel(entries: [Self.file("notes", size: 1, modified: date)])
        defer { close(model) }
        let url = try await model.copyForOpening("notes")
        let folder = ArchiveEntry(path: "notes", isDirectory: true, size: nil, compressedSize: nil, modificationDate: date)
        let reverted = makeModel(entries: [folder, Self.file("notes/inner", size: 1)], openedFiles: model.openedFiles)
        // The folder's size is its contents': the same as the file's.
        #expect(reverted.item(at: "notes")?.size == 1)

        try edit(url, to: "edited")
        let changed = try #require(reverted.changedOpenedFiles().first)
        #expect(reverted.wouldReplace(changed))
        #expect(await reverted.update(from: changed) == false)
        #expect(reverted.item(at: "notes/inner") != nil)
        #expect(reverted.changes.removedPaths.isEmpty)
    }

    /// While the item is still being extracted for the copy, the user deletes it, adds their own
    /// file of that name and saves: the copy stands for no item, so putting it back takes a choice
    /// and the user's file stays.
    @Test(.timeLimit(.minutes(1)))
    func saveDuringTheExtractionThatReplacedTheItemIsAsked() async throws {
        let started = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let reader = ExtractionGateReader(base: FakeReader(entries: [Self.file("notes", size: 1)]),
                                          started: started.continuation, release: release.stream)
        let model = ArchiveModel(reader: reader, undoManager: nil, openedFiles: OpenedFiles(in: copiesFolder))
        defer { close(model) }
        let task = Task { try await model.copyForOpening("notes") }
        for await _ in started.stream { break }
        model.remove(["notes"])
        model.add([try ownFile("notes")], to: "")
        // The saved archive's "notes" is the user's file, with the same metadata as the old one.
        model.didSave(reader: FakeReader(entries: [Self.file("notes", size: 1)]))
        release.continuation.yield()
        let url = try await task.value

        try edit(url, to: "edited")
        let changed = try #require(model.changedOpenedFiles().first)
        #expect(model.wouldReplace(changed))
        #expect(await model.update(from: changed) == false)
        #expect(model.item(at: "notes")?.isPendingAddition == false)
    }

    // MARK: - View > Text Encoding

    /// A store in a defaults suite of its own (`makeTestDefaults`), so a reopen never writes the app's
    /// choices. The caller removes the suite with `removeTestDefaults`.
    private static func scratchStore() -> (store: ArchiveNameEncodingStore, defaults: UserDefaults, suite: String) {
        let (defaults, suite) = makeTestDefaults("OpenedFileModelTests")
        return (ArchiveNameEncodingStore(defaults: defaults), defaults, suite)
    }

    /// `path`, a CP1251 name, as a CP866 reading shows its bytes.
    private static func cp866Reading(of path: String) -> String {
        String(data: path.data(using: .windowsCP1251)!, encoding: .testCP866)!.precomposedStringWithCanonicalMapping
    }

    /// M-1: a copy opened before View > Text Encoding renamed its item stands for that item under the new
    /// name. A change goes back over it, not in next to it under the old reading, and a new item left next to
    /// the copy goes in the renamed folder.
    @Test func copyFollowsItsItemThroughATextEncodingSwitch() async throws {
        let zip = try LegacyZip.write(["Папка/", "Папка/Отчёт.txt", "readme.txt"], as: .windowsCP1251)
        defer { try? FileManager.default.removeItem(at: zip.deletingLastPathComponent()) }
        let (store, defaults, suite) = Self.scratchStore()
        defer { removeTestDefaults(defaults, suite: suite) }
        let model = ArchiveModel(reader: try await Archive.open(at: zip), undoManager: nil,
                                 openedFiles: OpenedFiles(in: copiesFolder))
        model.nameEncodingStore = store
        defer { close(model) }
        let url = try await model.copyForOpening("Папка/Отчёт.txt")
        let readme = try await model.copyForOpening("readme.txt")

        try await model.reopen(nameEncoding: .specific(.testCP866))

        let folder = Self.cp866Reading(of: "Папка")
        let renamed = Self.cp866Reading(of: "Папка/Отчёт.txt")
        #expect(model.item(at: renamed) != nil && model.item(at: "Папка/Отчёт.txt") == nil)
        #expect(model.openedFiles.files.map(\.path) == [renamed, "readme.txt"])
        try edit(url, to: "edited")
        try edit(readme, to: "readme edited")
        let exported = url.deletingLastPathComponent().appendingPathComponent("Отчёт.pdf")
        try Data("export".utf8).write(to: exported)
        let changed = model.changedOpenedFiles()
        #expect(changed.map(\.path) == [renamed, "readme.txt", folder + "/Отчёт.pdf"])
        #expect(!changed.contains(where: model.wouldReplace))

        for file in changed { #expect(await model.update(from: file)) }

        // Replaced in place: no second item under the old reading, in a folder of its own.
        #expect(model.children(of: "").map(\.name).sorted() == [folder, "readme.txt"].sorted())
        #expect(model.children(of: folder).map(\.name).sorted()
                == ["Отчёт.pdf", Self.cp866Reading(of: "Отчёт.txt")].sorted())
        #expect(try await contents(of: renamed, in: model) == "edited")
    }

    /// M-1 fallback: when the two listings don't line up entry by entry (here one entry's size differs),
    /// no item can be paired, so a copy stands for none and keeps its path, as after any save.
    @Test func copyOfAnItemTheSwitchCantPairStandsForNone() async throws {
        let (store, defaults, suite) = Self.scratchStore()
        defer { removeTestDefaults(defaults, suite: suite) }
        let model = makeModel(entries: [Self.file("a", size: 1), Self.file("b", size: 2)])
        model.nameEncodingStore = store
        defer { close(model) }
        _ = try await model.copyForOpening("a")
        let relisted = FakeReader(entries: [Self.file("x", size: 1), Self.file("y", size: 3)],
                                  nameEncoding: .specific(.testCP866))

        try await model.reopen(nameEncoding: .specific(.testCP866)) { _, _, _ in relisted }

        #expect(model.openedFiles.files.map(\.path) == ["a"])
        #expect(model.openedFiles.files.map(\.itsItems) == [[]])
    }

    /// M-1: listings pair up only entry by entry with their folders paired too; a real folder entry
    /// may come after its children.
    @Test func switchPairsEntriesOnlyWithTheirFolders() {
        let pairs = ArchiveModel.renamedPaths(from: [Self.file("A/b", size: 1), Self.folder("A"), Self.file("c")],
                                              to: [Self.file("X/b", size: 1), Self.folder("X"), Self.file("c")])
        #expect(pairs == ["A/b": "X/b", "A": "X"])
        // A name split at a "/" lands in another folder: nothing pairs.
        #expect(ArchiveModel.renamedPaths(from: [Self.folder("A"), Self.file("A/b", size: 1)],
                                          to: [Self.folder("X"), Self.file("Y/b", size: 1)]).isEmpty)
        // Two names merged into one path: nothing pairs.
        #expect(ArchiveModel.renamedPaths(from: [Self.file("a"), Self.file("b")],
                                          to: [Self.file("x"), Self.file("x")]).isEmpty)
        // One path read from two names (NFC and NFD spellings): nothing pairs.
        #expect(ArchiveModel.renamedPaths(from: [Self.file("\u{E9}"), Self.file("e\u{301}")],
                                          to: [Self.file("x"), Self.file("y")]).isEmpty)
        // A different number of entries: nothing pairs, not even the first ones.
        #expect(ArchiveModel.renamedPaths(from: [Self.file("a", size: 1), Self.file("b", size: 1)],
                                          to: [Self.file("x", size: 1)]).isEmpty)
        // A folder and a file with the same size and date: nothing pairs.
        let sizeless = ArchiveEntry(path: "x", isDirectory: false, size: nil, compressedSize: nil, modificationDate: nil)
        #expect(ArchiveModel.renamedPaths(from: [Self.folder("A")], to: [sizeless]).isEmpty)
        // Another date: nothing pairs.
        let date = Date(timeIntervalSinceReferenceDate: 0)
        #expect(ArchiveModel.renamedPaths(from: [Self.file("a", size: 1, modified: date)],
                                          to: [Self.file("x", size: 1, modified: date + 2)]).isEmpty)
        // The same entries with each other's names pair up (the checks themselves leave a match alone).
        #expect(ArchiveModel.renamedPaths(from: [Self.file("a", size: 1, modified: date)],
                                          to: [Self.file("x", size: 1, modified: date)]) == ["a": "x"])
    }

    /// M-1: a new item tracked next to a copy (an export the user chose Don't Update for) is no archive
    /// entry; it follows its folder to the new name, so a later change goes in the renamed folder.
    @Test func trackedNewItemFollowsItsFolderThroughATextEncodingSwitch() async throws {
        let zip = try LegacyZip.write(["Папка/", "Папка/Отчёт.txt"], as: .windowsCP1251)
        defer { try? FileManager.default.removeItem(at: zip.deletingLastPathComponent()) }
        let (store, defaults, suite) = Self.scratchStore()
        defer { removeTestDefaults(defaults, suite: suite) }
        let model = ArchiveModel(reader: try await Archive.open(at: zip), undoManager: nil,
                                 openedFiles: OpenedFiles(in: copiesFolder))
        model.nameEncodingStore = store
        defer { close(model) }
        let url = try await model.copyForOpening("Папка/Отчёт.txt")
        let exported = url.deletingLastPathComponent().appendingPathComponent("Отчёт.pdf")
        try Data("export".utf8).write(to: exported)
        let export = try #require(model.changedOpenedFiles().first { $0.path == "Папка/Отчёт.pdf" })
        model.markSeen(export)
        #expect(model.openedFiles.files.map(\.path) == ["Папка/Отчёт.txt", "Папка/Отчёт.pdf"])

        try await model.reopen(nameEncoding: .specific(.testCP866))

        let folder = Self.cp866Reading(of: "Папка")
        #expect(model.openedFiles.files.map(\.path) == [Self.cp866Reading(of: "Папка/Отчёт.txt"), folder + "/Отчёт.pdf"])
        try Data("export, changed".utf8).write(to: exported)
        #expect(model.changedOpenedFiles().map(\.path) == [folder + "/Отчёт.pdf"])
    }

    /// A tracked new item whose name starts with a combining mark or a ZWJ keeps its whole name as it
    /// follows its renamed folder: after "/" such a scalar makes one Character with the "/", so the name
    /// is cut from the path by Unicode scalars, never by Characters.
    @Test(arguments: ["\u{301}x.pdf", "\u{200D}\u{1F468}\u{200D}\u{1F469}.pdf"])
    func trackedNewItemKeepsALeadingMarkThroughATextEncodingSwitch(name: String) async throws {
        let (defaults, suite) = makeTestDefaults("OpenedFileModelTests")
        defer { removeTestDefaults(defaults, suite: suite) }
        let model = makeModel(entries: [Self.folder("A"), Self.file("A/b")])
        model.nameEncodingStore = ArchiveNameEncodingStore(defaults: defaults)
        defer { close(model) }
        let url = try await model.copyForOpening("A/b")
        try Data("export".utf8).write(to: url.deletingLastPathComponent().appendingPathComponent(name))
        let export = try #require(model.changedOpenedFiles().first {
            Array($0.path.unicodeScalars) == Array(("A/" + name).unicodeScalars)
        })
        model.markSeen(export)
        let relisted = FakeReader(entries: [Self.folder("X"), Self.file("X/b")], nameEncoding: .specific(.testCP866))

        try await model.reopen(nameEncoding: .specific(.testCP866)) { _, _, _ in relisted }

        let paths = model.openedFiles.files.map { Array($0.path.unicodeScalars) }
        #expect(paths == ["X/b", "X/" + name].map { Array($0.unicodeScalars) })
    }

    // MARK: Edits made in the preview (iOS Markup)

    /// Quick Look's edited copy goes in at the previewed item's place as one step "Update “name”", as a
    /// snapshot named as the item: the edited copy itself (Quick Look's) is left alone, and undo brings the
    /// item back.
    @Test func previewEditGoesInAsOneNamedUpdate() async throws {
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        let model = makeModel(undoManager: undoManager)
        defer { close(model) }
        try FileManager.default.createDirectory(at: ownFolder, withIntermediateDirectories: true)
        let edited = ownFolder.appendingPathComponent("notes-markup.txt")
        try Data("marked up".utf8).write(to: edited)

        undoManager.beginUndoGrouping()
        let snapshot = try #require(await model.updateFromPreview("docs/notes.txt", edited: edited))
        undoManager.endUndoGrouping()

        #expect(snapshot != edited && snapshot.lastPathComponent == "notes.txt")
        #expect(model.item(at: "docs/notes.txt")?.isPendingAddition == true)
        #expect(model.changes.additions.map(\.sourceURL) == [snapshot])
        #expect(try await model.localFileURL(for: "docs/notes.txt", purpose: .preview) == snapshot)
        #expect(String(decoding: try Data(contentsOf: snapshot), as: UTF8.self) == "marked up")
        #expect(FileManager.default.fileExists(atPath: edited.path), "Quick Look's copy was moved")
        #expect(model.openedFiles.files.isEmpty, "a preview edit isn't an opened copy to review on close")
        #expect(undoManager.undoActionName == "Update “notes.txt”")
        #expect(undoManager.canUndo && !undoManager.canRedo)

        undoManager.undo()
        #expect(model.item(at: "docs/notes.txt")?.isPendingAddition == false)
        #expect(!model.hasChanges)
    }

    /// A read-only archive, a folder or a missing item takes no preview edit: nothing changes.
    @Test(arguments: [(ArchiveFormat.rar, "docs/notes.txt"), (.zip, "docs"), (.zip, "gone.txt")])
    func previewEditIsRefused(format: ArchiveFormat, path: String) async throws {
        let model = makeModel(format: format)
        defer { close(model) }
        try FileManager.default.createDirectory(at: ownFolder, withIntermediateDirectories: true)
        let edited = ownFolder.appendingPathComponent("edited.txt")
        try Data("marked up".utf8).write(to: edited)

        #expect(await model.updateFromPreview(path, edited: edited) == nil)
        #expect(!model.hasChanges)
        #expect(copyFolders().isEmpty, "a refused edit left a snapshot behind")
    }
}

/// A `FakeReader` whose `extractToTemporaryFile` signals `started`, then waits for `release`.
private struct ExtractionGateReader: ArchiveReading {
    let base: FakeReader
    let started: AsyncStream<Void>.Continuation
    let release: AsyncStream<Void>

    var url: URL { base.url }
    var format: ArchiveFormat { base.format }
    var entries: [ArchiveEntry] { base.entries }
    var isEncrypted: Bool { base.isEncrypted }

    func extract(_ paths: [String]?, to directory: URL, progress: ArchiveProgressHandler?) async throws {
        try await base.extract(paths, to: directory, progress: progress)
    }

    func extractToTemporaryFile(_ path: String) async throws -> URL {
        started.yield()
        for await _ in release { break }
        return try await base.extractToTemporaryFile(path)
    }
}

/// Counts calls from `@Sendable` closures.
private final class Calls: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0

    var count: Int { lock.withLock { calls } }

    /// Counts one more call and returns its number, from 1.
    func next() -> Int {
        lock.withLock {
            calls += 1
            return calls
        }
    }
}

/// Where the Open With copies go (#3 slice 7): on macOS a `Kernir-OpenWith` folder in the per-user cache folder,
/// outside the sandbox container, since Preview detaches (Save As) a copy inside the opening app's container; the
/// temporary folder when that folder can't be had. And the launch sweep of the copies a crashed run left.
/// Every test works in a scratch folder of its own: none touches the real cache folder.
struct OpenedFilesLocationTests {
    private let scratch = FileManager.default.temporaryDirectory
        .appendingPathComponent("OpenedFilesLocationTests-\(UUID().uuidString)", isDirectory: true)

    private func makeScratch() throws {
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    #if os(macOS)
    /// The per-user cache folder (confstr) is outside the temporary folder (in the sandbox: outside the container),
    /// and the copies' folder in it ends in `Kernir-OpenWith`. Paths only: nothing is made.
    @Test func copiesFolderIsInTheUserCacheFolderOutsideTheTemporaryFolder() throws {
        let cache = try #require(OpenedFiles.userCacheDirectory())
        let folder = try #require(OpenedFiles.openWithFolder)
        #expect(folder.lastPathComponent == OpenedFiles.openWithFolderName)
        #expect(OpenedFiles.openWithFolderName == "Kernir-OpenWith")
        #expect(folder.deletingLastPathComponent().standardizedFileURL.path == cache.standardizedFileURL.path)
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL.path
        let resolved = folder.resolvingSymlinksInPath().standardizedFileURL.path
        #expect(!resolved.hasPrefix(temporary + "/") && resolved != temporary)
        #expect(!cache.path.contains("/Library/Containers/"))
    }
    #endif

    /// With a cache folder, the copies go in its `Kernir-OpenWith` folder, made when missing.
    @Test func parentIsTheOpenWithFolderOfTheCacheFolder() throws {
        try makeScratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let cache = scratch.appendingPathComponent("C", isDirectory: true)
        let temporary = scratch.appendingPathComponent("T", isDirectory: true)
        let parent = OpenedFiles.parent(cacheDirectory: cache, temporaryDirectory: temporary)
        #expect(parent.standardizedFileURL.path
                == cache.appendingPathComponent("Kernir-OpenWith").standardizedFileURL.path)
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: parent.path, isDirectory: &isDirectory) && isDirectory.boolValue)
        // Made already: the same folder again.
        #expect(OpenedFiles.parent(cacheDirectory: cache, temporaryDirectory: temporary).standardizedFileURL.path
                == parent.standardizedFileURL.path)
    }

    /// No cache folder (confstr failed), or one where the folder can't be made: the temporary folder, as before.
    @Test func parentFallsBackToTheTemporaryFolder() throws {
        try makeScratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let temporary = scratch.appendingPathComponent("T", isDirectory: true)
        #expect(OpenedFiles.parent(cacheDirectory: nil, temporaryDirectory: temporary) == temporary)
        // A file where the cache folder should be: nothing can be made in it.
        let blocked = scratch.appendingPathComponent("C")
        try Data("x".utf8).write(to: blocked)
        #expect(OpenedFiles.parent(cacheDirectory: blocked, temporaryDirectory: temporary) == temporary)
        // A file named Kernir-OpenWith in the cache folder: not a folder, so not used.
        let cache = scratch.appendingPathComponent("C2", isDirectory: true)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: cache.appendingPathComponent("Kernir-OpenWith"))
        #expect(OpenedFiles.parent(cacheDirectory: cache, temporaryDirectory: temporary) == temporary)
    }

    /// `OpenedFiles(in:)` keeps a given folder; only the default one is looked up, on first use.
    @MainActor @Test func givenParentIsKept() {
        #expect(OpenedFiles(in: scratch).parent == scratch)
    }

    /// The launch sweep deletes the `Kernir-<UUID>` folders older than the age, with what they hold, and nothing
    /// else: a recent one (another instance's), other names, a file, a symlink to a folder.
    @Test func removeLeftoversDeletesOnlyOldCopyFolders() throws {
        try makeScratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let fileManager = FileManager.default
        let now = Date()
        let old = now.addingTimeInterval(-OpenedFiles.leftoverMaxAge - 60)
        // As a copy is made: its file keeps the source's older date, the folder is created then.
        func folder(_ name: String, modified: Date) throws -> URL {
            let url = scratch.appendingPathComponent(name, isDirectory: true)
            try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
            let file = url.appendingPathComponent("dot.png")
            try Data("copy".utf8).write(to: file)
            try fileManager.setAttributes([.modificationDate: modified.addingTimeInterval(-60)], ofItemAtPath: file.path)
            try fileManager.setAttributes([.creationDate: modified, .modificationDate: modified], ofItemAtPath: url.path)
            return url
        }
        let stale = try folder("Kernir-\(UUID().uuidString)", modified: old)
        let recent = try folder("Kernir-\(UUID().uuidString)", modified: now.addingTimeInterval(-60))
        let preview = try folder("Kernir-Preview-\(UUID().uuidString)", modified: old)
        let other = try folder("Kernir-notauuid", modified: old)
        let target = try folder("target", modified: old)
        let link = scratch.appendingPathComponent("Kernir-\(UUID().uuidString)")
        try fileManager.createSymbolicLink(at: link, withDestinationURL: target)
        let file = scratch.appendingPathComponent("Kernir-\(UUID().uuidString)")
        try Data("x".utf8).write(to: file)
        try fileManager.setAttributes([.modificationDate: old], ofItemAtPath: file.path)
        // An old copy-named folder one level down (another folder's, not the swept one): left alone.
        let nestedParent = scratch.appendingPathComponent("elsewhere", isDirectory: true)
        try fileManager.createDirectory(at: nestedParent, withIntermediateDirectories: true)
        let nested = nestedParent.appendingPathComponent("Kernir-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: nested, withIntermediateDirectories: true)
        try fileManager.setAttributes([.modificationDate: old], ofItemAtPath: nested.path)

        OpenedFiles.removeLeftovers(in: scratch, now: now)

        #expect(!fileManager.fileExists(atPath: stale.path))
        for kept in [recent, preview, other, target, file, nested] {
            #expect(fileManager.fileExists(atPath: kept.path), "\(kept.lastPathComponent) was deleted")
        }
        #expect((try? fileManager.destinationOfSymbolicLink(atPath: link.path)) != nil)
        #expect(fileManager.fileExists(atPath: target.appendingPathComponent("dot.png").path))
    }

    /// A crashed run's copy the user edited in place (TextEdit writes the file, not the folder) is kept however old
    /// the folder is: anything in it modified after the folder was created, at any depth (a package's file too).
    /// An untouched one as old goes.
    @Test func removeLeftoversKeepsEditedCopies() throws {
        try makeScratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let fileManager = FileManager.default
        let now = Date()
        let old = now.addingTimeInterval(-OpenedFiles.leftoverMaxAge - 3600)
        func folder(edited: Date?, in package: Bool = false) throws -> URL {
            let url = scratch.appendingPathComponent("Kernir-\(UUID().uuidString)", isDirectory: true)
            let inner = package ? url.appendingPathComponent("note.rtfd", isDirectory: true) : url
            try fileManager.createDirectory(at: inner, withIntermediateDirectories: true)
            let file = inner.appendingPathComponent(package ? "TXT.rtf" : "note.txt")
            try Data("copy".utf8).write(to: file)
            let source = old.addingTimeInterval(-60)
            try fileManager.setAttributes([.modificationDate: edited ?? source], ofItemAtPath: file.path)
            if package {
                try fileManager.setAttributes([.modificationDate: source], ofItemAtPath: inner.path)
            }
            try fileManager.setAttributes([.creationDate: old, .modificationDate: old], ofItemAtPath: url.path)
            return url
        }
        let untouched = try folder(edited: nil)
        let edited = try folder(edited: old.addingTimeInterval(60))
        let editedPackage = try folder(edited: old.addingTimeInterval(60), in: true)

        OpenedFiles.removeLeftovers(in: scratch, now: now)

        #expect(!fileManager.fileExists(atPath: untouched.path))
        #expect(fileManager.fileExists(atPath: edited.appendingPathComponent("note.txt").path))
        #expect(fileManager.fileExists(atPath: editedPackage.appendingPathComponent("note.rtfd/TXT.rtf").path))
    }

    /// A symlink at the swept folder's path is not followed: what it points to keeps its old copy folders.
    @Test func removeLeftoversDoesNotFollowASymlinkedFolder() throws {
        try makeScratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let fileManager = FileManager.default
        let target = scratch.appendingPathComponent("target", isDirectory: true)
        let stale = target.appendingPathComponent("Kernir-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: stale, withIntermediateDirectories: true)
        let old = Date().addingTimeInterval(-OpenedFiles.leftoverMaxAge - 3600)
        try fileManager.setAttributes([.creationDate: old, .modificationDate: old], ofItemAtPath: stale.path)
        let link = scratch.appendingPathComponent(OpenedFiles.openWithFolderName)
        try fileManager.createSymbolicLink(at: link, withDestinationURL: target)

        OpenedFiles.removeLeftovers(in: link)

        #expect(fileManager.fileExists(atPath: stale.path))
    }

    /// A symlink named Kernir-OpenWith in the cache folder (to a folder, or dangling) is not used: the copies go in the
    /// temporary folder, and the link stays as it was.
    @Test func parentIgnoresASymlinkedOpenWithFolder() throws {
        try makeScratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let fileManager = FileManager.default
        let temporary = scratch.appendingPathComponent("T", isDirectory: true)
        let target = scratch.appendingPathComponent("target", isDirectory: true)
        try fileManager.createDirectory(at: target, withIntermediateDirectories: true)
        for (name, destination) in [("C", target), ("C2", scratch.appendingPathComponent("missing", isDirectory: true))] {
            let cache = scratch.appendingPathComponent(name, isDirectory: true)
            try fileManager.createDirectory(at: cache, withIntermediateDirectories: true)
            let link = cache.appendingPathComponent(OpenedFiles.openWithFolderName)
            try fileManager.createSymbolicLink(at: link, withDestinationURL: destination)
            #expect(OpenedFiles.parent(cacheDirectory: cache, temporaryDirectory: temporary) == temporary, "\(name)")
            #expect(try fileManager.destinationOfSymbolicLink(atPath: link.path) == destination.path)
        }
        #expect(!fileManager.fileExists(atPath: scratch.appendingPathComponent("missing").path))
    }

    /// Ages a copy's folder as a crashed run's would be: created and modified `old`, what it holds older still.
    private func ageCopyFolder(_ folder: URL, to old: Date) throws {
        let fileManager = FileManager.default
        for name in try fileManager.contentsOfDirectory(atPath: folder.path) {
            try fileManager.setAttributes([.modificationDate: old.addingTimeInterval(-60)],
                                          ofItemAtPath: folder.appendingPathComponent(name).path)
        }
        try fileManager.setAttributes([.creationDate: old, .modificationDate: old], ofItemAtPath: folder.path)
    }

    /// The copy folder a live `OpenedFiles` keeps (another instance's, `open -n`) is flock'd: the sweep leaves it
    /// however old and untouched, and takes an unheld stale one next to it. `close()` releases the lock: the folder,
    /// moved aside so close can't delete it and put back, is then swept.
    @MainActor @Test func removeLeftoversLeavesAFolderALiveOpenedFilesHolds() async throws {
        try makeScratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let fileManager = FileManager.default
        let source = scratch.appendingPathComponent("source.txt")
        try Data("copy".utf8).write(to: source)
        let parent = scratch.appendingPathComponent("OpenWith", isDirectory: true)
        let opened = OpenedFiles(in: parent)
        let copy = try await opened.copy(source, named: "note.txt", path: "note.txt",
                                         item: .saved(size: 4, modified: nil, isDirectory: false), asOf: 0)
        let folder = copy.deletingLastPathComponent()
        let now = Date()
        let old = now.addingTimeInterval(-OpenedFiles.leftoverMaxAge - 3600)
        try ageCopyFolder(folder, to: old)
        let stale = parent.appendingPathComponent("Kernir-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: stale, withIntermediateDirectories: true)
        try Data("copy".utf8).write(to: stale.appendingPathComponent("note.txt"))
        try ageCopyFolder(stale, to: old)

        OpenedFiles.removeLeftovers(in: parent, now: now)

        #expect(fileManager.fileExists(atPath: copy.path))
        #expect(!fileManager.fileExists(atPath: stale.path))

        let aside = scratch.appendingPathComponent("aside", isDirectory: true)
        try fileManager.moveItem(at: folder, to: aside)
        opened.close()
        try fileManager.moveItem(at: aside, to: folder)
        try ageCopyFolder(folder, to: old)

        OpenedFiles.removeLeftovers(in: parent, now: now)

        #expect(!fileManager.fileExists(atPath: folder.path))
    }

    /// A lock holds the folder it locked, not another folder put at its path since (nor a symlink to it), so a
    /// folder swapped in after the lock is never taken for it.
    @Test func openedFolderLockHoldsOnlyTheFolderItLocked() throws {
        try makeScratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let fileManager = FileManager.default
        let folder = scratch.appendingPathComponent("Kernir-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        let lock = try #require(OpenedFolderLock(folder))
        #expect(lock.isHolding(folder))

        let aside = scratch.appendingPathComponent("aside", isDirectory: true)
        try fileManager.moveItem(at: folder, to: aside)
        #expect(!lock.isHolding(folder))
        try fileManager.createSymbolicLink(at: folder, withDestinationURL: aside)
        #expect(!lock.isHolding(folder))
        try fileManager.removeItem(at: folder)
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        #expect(!lock.isHolding(folder))
        #expect(lock.isHolding(aside))
    }

    /// Why `folder`, which a sweep should have taken, stays: whether its lock (`OpenedFolderLock`) can be taken now
    /// (released at once), and each item in it, depth first (lstat: mode, age before `now`, or the errno of a failed
    /// lstat or listing). For a failure message only.
    private func leftoverDiagnosis(_ folder: URL, now: Date) -> String {
        let lockable = OpenedFolderLock(folder) != nil  // Not kept: released with the expression.
        var lines = ["lock takeable now: \(lockable)"]
        func describe(_ url: URL, as name: String) {
            var info = stat()
            guard lstat(url.path, &info) == 0 else {
                let code = errno
                lines.append("\(name): lstat errno \(code) \(String(cString: strerror(code)))")
                return
            }
            let age = Int(now.timeIntervalSince1970) - info.st_mtimespec.tv_sec
            lines.append("\(name): mode \(String(info.st_mode, radix: 8)) mtime \(age) s before now")
            guard info.st_mode & S_IFMT == S_IFDIR else { return }
            guard let directory = opendir(url.path) else {
                let code = errno
                lines.append("\(name)/: opendir errno \(code) \(String(cString: strerror(code)))")
                return
            }
            var names: [String] = []
            while let entry = readdir(directory) {
                let entryName = withUnsafeBytes(of: entry.pointee.d_name) { bytes in
                    String(decoding: bytes.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
                }
                if entryName != "." && entryName != ".." { names.append(entryName) }
            }
            closedir(directory)
            for entryName in names.sorted() {
                describe(url.appendingPathComponent(entryName), as: "\(name)/\(entryName)")
            }
        }
        describe(folder, as: folder.lastPathComponent)
        return lines.joined(separator: "; ")
    }

    /// Sets the modification date of `url` itself, a symlink not followed (lutimes).
    private func setLinkDate(_ url: URL, to date: Date) {
        let time = timeval(tv_sec: Int(date.timeIntervalSince1970), tv_usec: 0)
        var times = [time, time]
        #expect(lutimes(url.path, &times) == 0)
    }

    /// The sweep deletes through the lock, not by path: `removeFolder(named:in:)` deletes nothing while another
    /// folder has the locked folder's name (the locked one moved aside), and the locked folder, with what it holds,
    /// once it has it again. A symlink inside it is unlinked, never followed.
    @Test func openedFolderLockRemovesOnlyTheFolderItLocked() throws {
        try makeScratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let fileManager = FileManager.default
        let name = "Kernir-\(UUID().uuidString)"
        let folder = scratch.appendingPathComponent(name, isDirectory: true)
        try fileManager.createDirectory(at: folder.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data("copy".utf8).write(to: folder.appendingPathComponent("sub/note.txt"))
        let target = scratch.appendingPathComponent("target", isDirectory: true)
        try fileManager.createDirectory(at: target, withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: target.appendingPathComponent("mine.txt"))
        try fileManager.createSymbolicLink(at: folder.appendingPathComponent("sub/link"), withDestinationURL: target)
        let lock = try #require(OpenedFolderLock(folder))

        let aside = scratch.appendingPathComponent("aside", isDirectory: true)
        try fileManager.moveItem(at: folder, to: aside)
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("other".utf8).write(to: folder.appendingPathComponent("other.txt"))
        #expect(!lock.removeFolder(named: name, in: scratch))
        #expect(fileManager.fileExists(atPath: folder.appendingPathComponent("other.txt").path))
        #expect(fileManager.fileExists(atPath: aside.appendingPathComponent("sub/note.txt").path))

        try fileManager.removeItem(at: folder)
        try fileManager.moveItem(at: aside, to: folder)
        #expect(lock.removeFolder(named: name, in: scratch))
        #expect(!fileManager.fileExists(atPath: folder.path))
        #expect(fileManager.fileExists(atPath: target.appendingPathComponent("mine.txt").path))
    }

    /// A `DeviceOf` that puts the item named `name` on another volume (as a volume mounted there is: a mount point's
    /// st_dev is the mounted volume's); every other item keeps its own st_dev. Tests mount nothing.
    private static func onAnotherVolume(_ name: String) -> OpenedFolderLock.DeviceOf {
        { itemName, info in itemName == name ? info.st_dev &+ 1 : info.st_dev }
    }

    /// An old `Kernir-<UUID>` folder on another volume than the swept folder (a volume mounted at its name) is never
    /// listed, so neither sweep enters or empties it; an old one next to it, on the folder's own volume, is.
    @Test func leftoversSkipsAFolderOnAnotherVolume() throws {
        try makeScratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let fileManager = FileManager.default
        let now = Date()
        let old = now.addingTimeInterval(-OpenedFiles.leftoverMaxAge - 3600)
        let mounted = "Kernir-\(UUID().uuidString)"
        let stale = "Kernir-\(UUID().uuidString)"
        for name in [mounted, stale] {
            let folder = scratch.appendingPathComponent(name, isDirectory: true)
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("copy".utf8).write(to: folder.appendingPathComponent("note.txt"))
            try ageCopyFolder(folder, to: old)
        }

        let listed = OpenedFiles.leftovers(in: scratch, olderThan: OpenedFiles.leftoverMaxAge, now: now,
                                           deviceOf: Self.onAnotherVolume(mounted))

        #expect(listed.map(\.name) == [stale])
        // On one volume, both are listed.
        #expect(OpenedFiles.leftovers(in: scratch, olderThan: OpenedFiles.leftoverMaxAge, now: now)
            .map(\.name).sorted() == [mounted, stale].sorted())
    }

    /// A locked folder on another volume than its parent (a volume mounted at its name) is never emptied, deleted or
    /// changed: `removeFolder(named:in:)` fails, and the folder keeps everything in it, files at its top included, and
    /// its exact mode (0555: no u+w added). Locked on its parent's volume, the same folder goes.
    @Test func openedFolderLockNeverEmptiesAFolderOnAnotherVolume() throws {
        try makeScratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let fileManager = FileManager.default
        let name = "Kernir-\(UUID().uuidString)"
        let folder = scratch.appendingPathComponent(name, isDirectory: true)
        try fileManager.createDirectory(at: folder.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data("copy".utf8).write(to: folder.appendingPathComponent("note.txt"))
        try Data("copy".utf8).write(to: folder.appendingPathComponent("sub/inner.txt"))
        do {
            // Scoped: its flock goes with it, so the lock below can take the folder.
            let lock = try #require(OpenedFolderLock(folder, deviceOf: Self.onAnotherVolume(name)))
            // Restored when this scope ends, before the control below and the scratch folder's removal.
            defer { _ = chmod(folder.path, 0o755) }
            #expect(chmod(folder.path, 0o555) == 0)

            #expect(!lock.removeFolder(named: name, in: scratch))

            #expect(fileManager.fileExists(atPath: folder.appendingPathComponent("note.txt").path))
            #expect(fileManager.fileExists(atPath: folder.appendingPathComponent("sub/inner.txt").path))
            var status = stat()
            #expect(lstat(folder.path, &status) == 0 && status.st_mode & 0o7777 == 0o555)
        }

        // On its parent's volume (the real st_dev), the same folder goes, with everything in it.
        let sameVolume = try #require(OpenedFolderLock(folder))
        #expect(sameVolume.removeFolder(named: name, in: scratch))
        #expect(!fileManager.fileExists(atPath: folder.path))
    }

    /// A subfolder of the locked folder on another volume (a volume mounted there) is never entered or changed: it
    /// stays with what it holds and its exact mode (0555: no u+w added), so the locked folder stays too and
    /// `removeFolder(named:in:)` fails; the rest of it goes.
    @Test func openedFolderLockNeverEntersASubfolderOnAnotherVolume() throws {
        try makeScratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let fileManager = FileManager.default
        let name = "Kernir-\(UUID().uuidString)"
        let folder = scratch.appendingPathComponent(name, isDirectory: true)
        try fileManager.createDirectory(at: folder.appendingPathComponent("mounted"), withIntermediateDirectories: true)
        try fileManager.createDirectory(at: folder.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data("theirs".utf8).write(to: folder.appendingPathComponent("mounted/theirs.txt"))
        try Data("copy".utf8).write(to: folder.appendingPathComponent("note.txt"))
        try Data("copy".utf8).write(to: folder.appendingPathComponent("sub/inner.txt"))
        let mounted = folder.appendingPathComponent("mounted", isDirectory: true)
        // Restored before the scratch folder's removal (defers run last first), whatever the removal left.
        defer { _ = chmod(mounted.path, 0o755) }
        #expect(chmod(mounted.path, 0o555) == 0)
        let lock = try #require(OpenedFolderLock(folder, deviceOf: Self.onAnotherVolume("mounted")))

        #expect(!lock.removeFolder(named: name, in: scratch))

        #expect(fileManager.fileExists(atPath: folder.appendingPathComponent("mounted/theirs.txt").path))
        var status = stat()
        #expect(lstat(mounted.path, &status) == 0 && status.st_mode & 0o7777 == 0o555)
        #expect(!fileManager.fileExists(atPath: folder.appendingPathComponent("note.txt").path))
        #expect(!fileManager.fileExists(atPath: folder.appendingPathComponent("sub").path))
    }

    /// `removeFolder(named:in:)` takes a locked folder holding a 0000 subfolder with a file in it: the subfolder is
    /// made u+rwx, emptied and removed, then the folder itself goes.
    @Test func openedFolderLockRemovesAFolderWithAnUnreadableSubfolder() throws {
        try makeScratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let fileManager = FileManager.default
        let name = "Kernir-\(UUID().uuidString)"
        let folder = scratch.appendingPathComponent(name, isDirectory: true)
        let sub = folder.appendingPathComponent("sub", isDirectory: true)
        try fileManager.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data("copy".utf8).write(to: sub.appendingPathComponent("inner.txt"))
        // Restored before the scratch folder's removal (defers run last first), if the removal left anything.
        defer { _ = chmod(sub.path, 0o755) }
        #expect(chmod(sub.path, 0) == 0)
        let lock = try #require(OpenedFolderLock(folder))

        #expect(lock.removeFolder(named: name, in: scratch))

        #expect(!fileManager.fileExists(atPath: folder.path))
    }

    /// An old, untouched copy folder someone holds the lock of keeps all it holds; with the lock gone it is swept.
    /// It shows a held lock keeps the folder whole, not that the sweep locks before it looks (a sweep that looked
    /// first would keep it too): that order has no deterministic test here.
    @Test func removeLeftoversKeepsTheContentsOfALockedFolder() throws {
        try makeScratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let fileManager = FileManager.default
        let folder = scratch.appendingPathComponent("Kernir-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: folder.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data("copy".utf8).write(to: folder.appendingPathComponent("note.txt"))
        try Data("copy".utf8).write(to: folder.appendingPathComponent("sub/inner.txt"))
        let now = Date()
        let old = now.addingTimeInterval(-OpenedFiles.leftoverMaxAge - 3600)
        try fileManager.setAttributes([.modificationDate: old.addingTimeInterval(-60)],
                                      ofItemAtPath: folder.appendingPathComponent("sub/inner.txt").path)
        try ageCopyFolder(folder, to: old)

        do {  // The lock goes with this scope.
            let lock = try #require(OpenedFolderLock(folder))
            withExtendedLifetime(lock) {
                OpenedFiles.removeLeftovers(in: scratch, now: now)
                #expect(fileManager.fileExists(atPath: folder.appendingPathComponent("note.txt").path))
                #expect(fileManager.fileExists(atPath: folder.appendingPathComponent("sub/inner.txt").path))
            }
        }

        OpenedFiles.removeLeftovers(in: scratch, now: now)

        #expect(!fileManager.fileExists(atPath: folder.path))
    }

    /// An old copy folder with a subfolder the sweep can't read is not untouched (what it holds can't be looked at):
    /// it keeps everything, the readable file next to the subfolder too. Once readable again, it is swept.
    @Test func removeLeftoversKeepsAFolderWithAnUnreadableSubfolder() throws {
        try makeScratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let fileManager = FileManager.default
        let folder = scratch.appendingPathComponent("Kernir-\(UUID().uuidString)", isDirectory: true)
        let sub = folder.appendingPathComponent("sub", isDirectory: true)
        try fileManager.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data("copy".utf8).write(to: folder.appendingPathComponent("note.txt"))
        try Data("copy".utf8).write(to: sub.appendingPathComponent("inner.txt"))
        let now = Date()
        let old = now.addingTimeInterval(-OpenedFiles.leftoverMaxAge - 3600)
        try fileManager.setAttributes([.modificationDate: old.addingTimeInterval(-60)],
                                      ofItemAtPath: sub.appendingPathComponent("inner.txt").path)
        try ageCopyFolder(folder, to: old)
        // chmod dates nothing (it changes the status time only), so the folder still looks untouched by date.
        try fileManager.setAttributes([.posixPermissions: 0], ofItemAtPath: sub.path)
        // Runs before the scratch folder's removal (defers run last first), so that removal can go in.
        defer { try? fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sub.path) }

        OpenedFiles.removeLeftovers(in: scratch, now: now)

        #expect(fileManager.fileExists(atPath: folder.appendingPathComponent("note.txt").path))
        #expect(fileManager.fileExists(atPath: sub.path))

        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sub.path)
        OpenedFiles.removeLeftovers(in: scratch, now: now)

        // If the folder stays, the message tells why: whether its lock can be taken now, and what it still holds
        // (a sweep that never started on it keeps note.txt; one that stopped part way doesn't).
        #expect(!fileManager.fileExists(atPath: folder.path), "\(leftoverDiagnosis(folder, now: now))")
    }

    /// An old, untouched copy folder that is read-only (0555), with a read-only subfolder holding a file and a symlink
    /// to a read-only folder outside, and a symlink of its own to another (0500), is swept whole (each folder made
    /// writable first, as `ExclusiveCopy.removeItem` does); each symlink is unlinked, never followed, a chmod of a
    /// level's entries too: its target keeps its exact mode (no u+w added) and what it holds.
    @Test func removeLeftoversTakesAFolderWithReadOnlySubfolders() throws {
        try makeScratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let fileManager = FileManager.default
        let now = Date()
        let old = now.addingTimeInterval(-OpenedFiles.leftoverMaxAge - 3600)
        let target = scratch.appendingPathComponent("target", isDirectory: true)
        try fileManager.createDirectory(at: target, withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: target.appendingPathComponent("mine.txt"))
        let folder = scratch.appendingPathComponent("Kernir-\(UUID().uuidString)", isDirectory: true)
        let sub = folder.appendingPathComponent("sub", isDirectory: true)
        try fileManager.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data("copy".utf8).write(to: sub.appendingPathComponent("inner.txt"))
        let link = sub.appendingPathComponent("link")
        try fileManager.createSymbolicLink(at: link, withDestinationURL: target)
        let topTarget = scratch.appendingPathComponent("top-target", isDirectory: true)
        try fileManager.createDirectory(at: topTarget, withIntermediateDirectories: true)
        try Data("top".utf8).write(to: topTarget.appendingPathComponent("top.txt"))
        let topLink = folder.appendingPathComponent("top-link")
        try fileManager.createSymbolicLink(at: topLink, withDestinationURL: topTarget)
        try fileManager.setAttributes([.modificationDate: old.addingTimeInterval(-60)],
                                      ofItemAtPath: sub.appendingPathComponent("inner.txt").path)
        setLinkDate(link, to: old.addingTimeInterval(-60))
        setLinkDate(topLink, to: old.addingTimeInterval(-60))
        try ageCopyFolder(folder, to: old)
        // Restored before the scratch folder's removal (defers run last first), whatever the sweep left.
        defer {
            for url in [sub, folder, target, topTarget] { _ = chmod(url.path, 0o755) }
        }
        // chmod dates nothing: the folder still looks old and untouched. Neither target has u+w, so a chmod that
        // followed a symlink would show in its mode.
        #expect(chmod(target.path, 0o555) == 0)
        #expect(chmod(topTarget.path, 0o500) == 0)
        #expect(chmod(sub.path, 0o555) == 0)
        #expect(chmod(folder.path, 0o555) == 0)

        OpenedFiles.removeLeftovers(in: scratch, now: now)

        #expect(!fileManager.fileExists(atPath: folder.path))
        var status = stat()
        #expect(lstat(target.path, &status) == 0 && status.st_mode & 0o7777 == 0o555)
        #expect(try String(contentsOf: target.appendingPathComponent("mine.txt"), encoding: .utf8) == "mine")
        status = stat()
        #expect(lstat(topTarget.path, &status) == 0 && status.st_mode & 0o7777 == 0o500)
        #expect(try String(contentsOf: topTarget.appendingPathComponent("top.txt"), encoding: .utf8) == "top")
    }

    /// Symlinks in a swept folder (to a folder, to a file, one level down) are unlinked: what they point to stays.
    @Test func removeLeftoversUnlinksSymlinksAndKeepsTheirTargets() throws {
        try makeScratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let fileManager = FileManager.default
        let now = Date()
        let old = now.addingTimeInterval(-OpenedFiles.leftoverMaxAge - 3600)
        let target = scratch.appendingPathComponent("target", isDirectory: true)
        try fileManager.createDirectory(at: target, withIntermediateDirectories: true)
        let mine = target.appendingPathComponent("mine.txt")
        try Data("mine".utf8).write(to: mine)
        try fileManager.setAttributes([.modificationDate: old.addingTimeInterval(-60)], ofItemAtPath: mine.path)
        let folder = scratch.appendingPathComponent("Kernir-\(UUID().uuidString)", isDirectory: true)
        let sub = folder.appendingPathComponent("sub", isDirectory: true)
        try fileManager.createDirectory(at: sub, withIntermediateDirectories: true)
        let links = [(folder.appendingPathComponent("folderLink"), target),
                     (folder.appendingPathComponent("fileLink"), mine),
                     (sub.appendingPathComponent("folderLink"), target)]
        for (link, destination) in links {
            try fileManager.createSymbolicLink(at: link, withDestinationURL: destination)
            setLinkDate(link, to: old.addingTimeInterval(-60))
        }
        try fileManager.setAttributes([.modificationDate: old.addingTimeInterval(-60)], ofItemAtPath: sub.path)
        try fileManager.setAttributes([.creationDate: old, .modificationDate: old], ofItemAtPath: folder.path)

        OpenedFiles.removeLeftovers(in: scratch, now: now)

        #expect(!fileManager.fileExists(atPath: folder.path))
        #expect(try String(contentsOf: mine, encoding: .utf8) == "mine")
        #expect(try fileManager.contentsOfDirectory(atPath: target.path) == ["mine.txt"])
    }

    /// `discard(_:)` releases the lock of the copy's folder: held, the aged folder stays; moved aside so discard
    /// can't delete it, put back and aged again, it is swept.
    @MainActor @Test func removeLeftoversTakesAFolderAfterDiscard() async throws {
        try makeScratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let fileManager = FileManager.default
        let source = scratch.appendingPathComponent("source.txt")
        try Data("copy".utf8).write(to: source)
        let parent = scratch.appendingPathComponent("OpenWith", isDirectory: true)
        let opened = OpenedFiles(in: parent)
        defer { opened.close() }
        let copy = try await opened.copy(source, named: "note.txt", path: "note.txt",
                                         item: .saved(size: 4, modified: nil, isDirectory: false), asOf: 0)
        let folder = copy.deletingLastPathComponent()
        let now = Date()
        let old = now.addingTimeInterval(-OpenedFiles.leftoverMaxAge - 3600)
        try ageCopyFolder(folder, to: old)
        OpenedFiles.removeLeftovers(in: parent, now: now)
        #expect(fileManager.fileExists(atPath: copy.path))

        let aside = scratch.appendingPathComponent("aside", isDirectory: true)
        try fileManager.moveItem(at: folder, to: aside)
        opened.discard(copy)
        try fileManager.moveItem(at: aside, to: folder)
        try ageCopyFolder(folder, to: old)

        OpenedFiles.removeLeftovers(in: parent, now: now)

        #expect(!fileManager.fileExists(atPath: folder.path))
    }

    /// `discardSnapshot(_:)` releases the lock of the snapshot's folder: held, the aged folder stays; moved aside
    /// so discard can't delete it, put back and aged again, it is swept.
    @MainActor @Test func removeLeftoversTakesAFolderAfterDiscardSnapshot() async throws {
        try makeScratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let fileManager = FileManager.default
        let source = scratch.appendingPathComponent("source.txt")
        try Data("copy".utf8).write(to: source)
        let parent = scratch.appendingPathComponent("OpenWith", isDirectory: true)
        let opened = OpenedFiles(in: parent)
        defer { opened.close() }
        _ = try await opened.copy(source, named: "note.txt", path: "note.txt",
                                  item: .saved(size: 4, modified: nil, isDirectory: false), asOf: 0)
        let snapshot = try await opened.snapshot(of: try #require(opened.files.first)).url
        let folder = snapshot.deletingLastPathComponent()
        let now = Date()
        let old = now.addingTimeInterval(-OpenedFiles.leftoverMaxAge - 3600)
        try ageCopyFolder(folder, to: old)
        OpenedFiles.removeLeftovers(in: parent, now: now)
        #expect(fileManager.fileExists(atPath: snapshot.path))

        let aside = scratch.appendingPathComponent("aside", isDirectory: true)
        try fileManager.moveItem(at: folder, to: aside)
        opened.discardSnapshot(snapshot)
        try fileManager.moveItem(at: aside, to: folder)
        try ageCopyFolder(folder, to: old)

        OpenedFiles.removeLeftovers(in: parent, now: now)

        #expect(!fileManager.fileExists(atPath: folder.path))
    }

    /// Makes a copy in `parent` with an `OpenedFiles` that is gone when this returns, never closed.
    @MainActor private func copyLeftBehind(of source: URL, in parent: URL) async throws -> URL {
        let opened = OpenedFiles(in: parent)
        return try await opened.copy(source, named: "note.txt", path: "note.txt",
                                     item: .saved(size: 4, modified: nil, isDirectory: false), asOf: 0)
    }

    /// An `OpenedFiles` that goes away without `close()` releases its locks: its old copy folder, left behind as a
    /// crashed run's, is swept.
    @MainActor @Test func removeLeftoversTakesAFolderOfAnOpenedFilesGone() async throws {
        try makeScratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let source = scratch.appendingPathComponent("source.txt")
        try Data("copy".utf8).write(to: source)
        let parent = scratch.appendingPathComponent("OpenWith", isDirectory: true)
        let folder = try await copyLeftBehind(of: source, in: parent).deletingLastPathComponent()
        #expect(FileManager.default.fileExists(atPath: folder.path))
        let now = Date()
        try ageCopyFolder(folder, to: now.addingTimeInterval(-OpenedFiles.leftoverMaxAge - 3600))

        OpenedFiles.removeLeftovers(in: parent, now: now)

        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    /// A missing folder (no copy was ever made there) is no error.
    @Test func removeLeftoversInAMissingFolderDoesNothing() {
        OpenedFiles.removeLeftovers(in: scratch.appendingPathComponent("missing", isDirectory: true))
        #expect(!FileManager.default.fileExists(atPath: scratch.path))
    }

    /// The tests' folder of run folders (`ArchiveDocument.openedFilesParent`): a crashed run's old folder is swept
    /// as the launch sweep sweeps a copies' folder, then taken itself once empty, in the same pass (its deletions date
    /// it now). A run folder holding an edited copy keeps it and stays; a recent one (a live run's) and a symlinked
    /// one are left alone.
    @Test func removeLeftoverRunsSweepsOldRunFoldersThenTakesThemEmpty() throws {
        try makeScratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let fileManager = FileManager.default
        let now = Date()
        let old = now.addingTimeInterval(-OpenedFiles.leftoverMaxAge - 3600)
        func run(_ url: URL, modified: Date, editedCopy: Bool = false) throws -> URL {
            let copy = url.appendingPathComponent("Kernir-\(UUID().uuidString)", isDirectory: true)
            try fileManager.createDirectory(at: copy, withIntermediateDirectories: true)
            try Data("copy".utf8).write(to: copy.appendingPathComponent("note.txt"))
            try ageCopyFolder(copy, to: old)
            if editedCopy {
                try fileManager.setAttributes([.modificationDate: old.addingTimeInterval(60)],
                                              ofItemAtPath: copy.appendingPathComponent("note.txt").path)
            }
            try fileManager.setAttributes([.creationDate: old.addingTimeInterval(-3600), .modificationDate: modified],
                                          ofItemAtPath: url.path)
            return copy
        }
        func runFolder() -> URL { scratch.appendingPathComponent("Kernir-\(UUID().uuidString)", isDirectory: true) }
        let crashed = runFolder()
        _ = try run(crashed, modified: old)
        let edited = runFolder()
        let editedCopy = try run(edited, modified: old, editedCopy: true)
        let recent = runFolder()
        let recentCopy = try run(recent, modified: now.addingTimeInterval(-60))
        let target = scratch.appendingPathComponent("target", isDirectory: true)
        let targetCopy = try run(target, modified: old)
        let link = runFolder()
        try fileManager.createSymbolicLink(at: link, withDestinationURL: target)

        OpenedFiles.removeLeftoverRuns(in: scratch, now: now)

        #expect(!fileManager.fileExists(atPath: crashed.path))
        for kept in [editedCopy, recentCopy, targetCopy] {
            #expect(fileManager.fileExists(atPath: kept.appendingPathComponent("note.txt").path),
                    "\(kept.deletingLastPathComponent().lastPathComponent)'s copy was deleted")
        }
        #expect((try? fileManager.destinationOfSymbolicLink(atPath: link.path)) != nil)
    }

    /// A run folder someone holds the lock of (a live run's, `ArchiveDocument.openedFilesParent`) is left whole
    /// however old: the sweep locks it before it sweeps the copy folders in it, so even an old, untouched copy there
    /// stays. With the lock gone, the run folder and its copy are swept.
    @Test func removeLeftoverRunsLeavesALockedRunFolderWhole() throws {
        try makeScratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let fileManager = FileManager.default
        let now = Date()
        let old = now.addingTimeInterval(-OpenedFiles.leftoverMaxAge - 3600)
        let runFolder = scratch.appendingPathComponent("Kernir-\(UUID().uuidString)", isDirectory: true)
        let copy = runFolder.appendingPathComponent("Kernir-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: copy, withIntermediateDirectories: true)
        try Data("copy".utf8).write(to: copy.appendingPathComponent("note.txt"))
        try ageCopyFolder(copy, to: old)
        try fileManager.setAttributes([.creationDate: old.addingTimeInterval(-3600), .modificationDate: old],
                                      ofItemAtPath: runFolder.path)

        do {  // The lock goes with this scope.
            let lock = try #require(OpenedFolderLock(runFolder))
            withExtendedLifetime(lock) {
                OpenedFiles.removeLeftoverRuns(in: scratch, now: now)
                #expect(fileManager.fileExists(atPath: copy.appendingPathComponent("note.txt").path))
            }
        }

        OpenedFiles.removeLeftoverRuns(in: scratch, now: now)

        #expect(!fileManager.fileExists(atPath: runFolder.path))
    }
}
