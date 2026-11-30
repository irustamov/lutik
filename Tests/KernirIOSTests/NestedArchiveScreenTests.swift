import Foundation
import Testing
import KernirCore
@testable import Kernir

/// #6 S2: opening an archive entry as a nested archive, and the nested document's rules (never
/// saved in place, Save is Save As Copy, Don't Save discards, no Keychain). In `ScreenStateTests`
/// for its `.serialized`: `ArchiveDocument.engine` is a process-wide test seam.
extension ScreenStateTests {
    private static let nestedEntries: [ArchiveEntry] = [
        ArchiveEntry(path: "README.md", isDirectory: false, size: 12, compressedSize: 10, modificationDate: nil),
        ArchiveEntry(path: "dir", isDirectory: true, size: nil, compressedSize: nil, modificationDate: nil),
        ArchiveEntry(path: "dir/inner.zip", isDirectory: false, size: 20, compressedSize: 20, modificationDate: nil),
        ArchiveEntry(path: "dir/sources.tgz", isDirectory: false, size: 20, compressedSize: 20, modificationDate: nil),
        ArchiveEntry(path: "docs", isDirectory: true, size: nil, compressedSize: nil, modificationDate: nil),
        ArchiveEntry(path: "lib", isDirectory: true, size: nil, compressedSize: nil, modificationDate: nil),
        ArchiveEntry(path: "docs/report.docx", isDirectory: false, size: 20, compressedSize: 20, modificationDate: nil),
        ArchiveEntry(path: "lib/tool.jar", isDirectory: false, size: 20, compressedSize: 20, modificationDate: nil),
    ]

    /// A fresh folder standing in for the temporary directory, so only this test's copies are in it.
    private func nestedFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("NestedScreenTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Opens a ZIP fixture copy whose fake reader lists `nestedEntries`, copies going to a folder of the test's.
    private func openParent(delay: Duration = .zero, fake: FakeEngine? = nil) async throws -> (ScreenState, URL) {
        let url = try Fixture.copy("zip/deflate.zip")
        // Read on the main actor: the reader closure is @Sendable.
        let entries = Self.nestedEntries
        ArchiveDocument.engine = (fake ?? FakeEngine(reader: { url in
            FakeReader(entries: entries, url: url, extractDelay: delay)
        })).engine
        defer { ArchiveDocument.engine = .live }
        let document = ArchiveDocument(fileURL: url)
        #expect(await document.openOnMain())
        let state = ScreenState(document: document)
        state.nestedCopyDirectory = try nestedFolder()
        return (state, state.nestedCopyDirectory)
    }

    /// A nested document on a copy of `zip/deflate.zip` (fake reader), with README.md removed.
    private func openNestedEdited(_ fake: FakeEngine, keychainService: String = KeychainPasswordStore.service)
        async throws -> ArchiveDocument {
        let folder = try nestedFolder()
        let copy = try await NestedArchiveCopy.make(from: try Fixture.copy("zip/deflate.zip"), name: "inner.zip", in: folder)
        ArchiveDocument.engine = fake.engine
        defer { ArchiveDocument.engine = .live }
        let document = ArchiveDocument(fileURL: copy, keychainService: keychainService)
        document.isNestedCopy = true
        #expect(await document.openOnMain())
        try #require(document.session.model).remove(["README.md"])
        for _ in 0..<100 where !document.hasUnsavedChanges { try await Task.sleep(for: .milliseconds(10)) }
        #expect(document.hasUnsavedChanges)
        return document
    }

    @Test func nestedRoutingByName() async throws {
        let (state, folder) = try await openParent()
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = try #require(state.model)
        let routes = ["dir", "dir/inner.zip", "dir/sources.tgz", "docs/report.docx", "lib/tool.jar"].map {
            model.item(at: $0).map(state.opening(for:))
        }
        #expect(routes == [.folder, .nestedArchive, .nestedArchive, .preview, .preview])
        var opened: [String] = []
        state.openFolder = { opened.append($0) }
        await state.open("dir")
        #expect(opened == ["dir"])
        await state.open("docs/report.docx")
        #expect(state.previewURL?.lastPathComponent == "report.docx")
        await state.document.closeOnMain()
    }

    /// The copy lives in its own folder, not the reader's cache, and outlives the parent's reader.
    @Test func nestedCopyOutlivesParentReader() async throws {
        let (state, folder) = try await openParent()
        defer { try? FileManager.default.removeItem(at: folder) }
        var presented: [URL] = []
        state.openNestedArchive = { presented.append($0) }
        await state.open("dir/inner.zip")
        let copy = try #require(presented.first)
        #expect(state.alert == nil)
        #expect(NestedArchiveCopy.isCopy(copy))
        #expect(copy.lastPathComponent == "inner.zip")
        #expect(copy.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL
            == folder.standardizedFileURL)
        await state.document.closeOnMain()
        FakeReader.removeTemporaryFiles() // the parent reader's cache goes
        #expect(try String(contentsOf: copy, encoding: .utf8) == "dir/inner.zip")
    }

    /// Cancel on the progress sheet while extracting: nothing presented, no copy left, no alert.
    @Test func nestedCancelLeavesNoCopy() async throws {
        let (state, folder) = try await openParent(delay: .seconds(30))
        defer { try? FileManager.default.removeItem(at: folder) }
        state.preparingSheetDelay = .zero
        var presented: [URL] = []
        state.openNestedArchive = { presented.append($0) }
        let opening = Task { await state.openNested("dir/inner.zip") }
        try await waitUntil { state.progress != nil }
        #expect(state.progress != nil)
        #expect(state.progress?.title == "Opening “inner.zip”…")
        let cancel = try #require(state.progress?.cancel)
        cancel()
        await opening.value
        #expect(presented.isEmpty)
        #expect(state.alert == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        await state.document.closeOnMain()
    }

    /// A nested copy waiting for the progress sheet to go, replaced by a preview, is removed.
    @Test func droppedPendingNestedRemovesCopy() async throws {
        let (state, folder) = try await openParent(delay: .milliseconds(400))
        defer { try? FileManager.default.removeItem(at: folder) }
        var presented: [URL] = []
        state.openNestedArchive = { presented.append($0) }
        let opening = Task { await state.openNested("dir/inner.zip") }
        try await waitUntil { state.progress != nil }
        #expect(state.progress != nil)
        state.progressSheetDidAppear()
        await opening.value
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 1)
        await state.preview("README.md")
        // Removed off the main thread.
        try await waitUntil { (try? FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty) == true }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        state.progressSheetDidDismiss()
        #expect(presented.isEmpty)
        #expect(state.previewURL?.lastPathComponent == "README.md")
        await state.document.closeOnMain()
    }

    /// In-place saves of a nested copy are refused silently: nothing written, the file byte-identical.
    @Test func nestedCopyRefusesInPlaceSave() async throws {
        let fake = FakeEngine()
        let document = try await openNestedEdited(fake)
        defer { NestedArchiveCopy.remove(document.fileURL) }
        let before = try Data(contentsOf: document.fileURL)
        #expect(await document.commitSave() == false)
        #expect(await document.autosaveOnMain() == false)
        #expect(fake.writeCalls.isEmpty)
        #expect(document.session.saveError == nil)
        #expect(document.session.saveFraction == nil)
        #expect(document.session.model?.hasChanges == true)
        await document.closeOnMain()
        #expect(fake.writeCalls.isEmpty)
        #expect(try Data(contentsOf: document.fileURL) == before)
    }

    /// The `contents(forType:)` backstop refuses a nested copy too, for a save that didn't go
    /// through `save(to:for:completionHandler:)`.
    @Test func nestedCopyBackstopRefusesContents() async throws {
        let fake = FakeEngine()
        let document = try await openNestedEdited(fake)
        defer { NestedArchiveCopy.remove(document.fileURL) }
        #expect(throws: CocoaError.self) { try document.contents(forType: "public.zip-archive") }
        await document.closeOnMain()
        #expect(fake.writeCalls.isEmpty)
    }

    /// Save in a nested archive is Save As Copy; a moved copy makes it clean until the next edit.
    @Test func nestedSaveAsCopyMakesItClean() async throws {
        let fake = FakeEngine()
        let state = ScreenState(document: try await openNestedEdited(fake))
        defer { NestedArchiveCopy.remove(state.document.fileURL) }
        #expect(state.hasUnsavedEdits && state.canSaveNow)
        await state.save()
        let request = try #require(state.saveAsCopyRequest)
        state.confirmSaveAsCopy(request.settings)
        await state.saveOptionsSheetDidDismiss()
        #expect(state.movingCopy != nil)
        state.copyMoveDidFinish(moved: true)
        #expect(!state.hasUnsavedEdits && !state.canSaveNow)
        #expect(state.hasChanges, "the model keeps its edits")
        #expect(fake.writeCalls.count == 1, "the copy only")
        try #require(state.model).remove(["notes.txt"])
        #expect(state.hasUnsavedEdits)
        await state.document.closeOnMain()
    }

    /// Don't Save closes without writing: the parent and the copy stay byte-identical.
    @Test func nestedDiscardLeavesFilesIdentical() async throws {
        let (parent, folder) = try await openParent()
        defer { try? FileManager.default.removeItem(at: folder) }
        let parentBytes = try Data(contentsOf: parent.document.fileURL)
        let fake = FakeEngine()
        let state = ScreenState(document: try await openNestedEdited(fake))
        defer { NestedArchiveCopy.remove(state.document.fileURL) }
        let copyBytes = try Data(contentsOf: state.document.fileURL)
        var closes = 0
        state.closeDocument = { closes += 1 }
        state.requestDone()
        #expect(state.isDoneAlertShown && closes == 0)
        state.doneAlertDiscard()
        #expect(closes == 1 && !state.document.hasUnsavedChanges)
        await state.document.closeOnMain()
        #expect(fake.writeCalls.isEmpty)
        #expect(try Data(contentsOf: state.document.fileURL) == copyBytes)
        #expect(try Data(contentsOf: parent.document.fileURL) == parentBytes)
        await parent.document.closeOnMain()
    }

    /// Done that ends without closing tells `doneDidCancel` (what waited for the close is dropped):
    /// the alert's Cancel, "Save…" with its options sheet cancelled, or its file mover cancelled.
    /// "Save…" whose copy is moved closes instead.
    @Test func nestedDoneCancelPathsReportCancel() async throws {
        let fake = FakeEngine()
        let state = ScreenState(document: try await openNestedEdited(fake))
        defer { NestedArchiveCopy.remove(state.document.fileURL) }
        var closes = 0
        var cancels = 0
        state.closeDocument = { closes += 1 }
        state.doneDidCancel = { cancels += 1 }

        state.requestDone()
        state.doneAlertCancel()
        #expect(cancels == 1 && closes == 0)

        state.requestDone()
        state.doneAlertSave()
        #expect(state.saveAsCopyRequest != nil && cancels == 1)
        state.cancelSaveAsCopy()
        #expect(cancels == 2 && closes == 0)

        state.requestDone()
        state.doneAlertSave()
        state.confirmSaveAsCopy(try #require(state.saveAsCopyRequest).settings)
        await state.saveOptionsSheetDidDismiss()
        #expect(state.movingCopy != nil && cancels == 2)
        state.copyMoveDidFinish()
        #expect(cancels == 3 && closes == 0)

        state.requestDone()
        state.doneAlertSave()
        state.confirmSaveAsCopy(try #require(state.saveAsCopyRequest).settings)
        await state.saveOptionsSheetDidDismiss()
        state.copyMoveDidFinish(moved: true)
        #expect(cancels == 3 && closes == 1)

        // A Save As Copy of its own (not Done's) cancelled tells no one.
        try #require(state.model).remove(["notes.txt"])
        state.beginSaveAsCopy()
        state.cancelSaveAsCopy()
        #expect(cancels == 3)
        await state.document.closeOnMain()
    }

    /// The password of a nested copy is never remembered, and the sheet doesn't offer it.
    @Test func nestedCopyNeverRemembersPassword() async throws {
        let service = "com.kernir.app.tests.\(UUID().uuidString)"
        let folder = try nestedFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let copy = try await NestedArchiveCopy.make(from: try Fixture.copy("zip/deflate.zip"), name: "inner.zip", in: folder)
        ArchiveDocument.engine = FakeEngine(password: "kernir").engine
        defer { ArchiveDocument.engine = .live }
        let document = ArchiveDocument(fileURL: copy, keychainService: service)
        document.isNestedCopy = true
        defer { KeychainPasswordStore.remove(for: copy, service: service) }
        #expect(await document.openOnMain())
        let state = ScreenState(document: document)
        #expect(!state.offersRememberPassword)
        await state.unlock(password: "kernir", remember: true)
        #expect(state.model != nil)
        #expect(KeychainPasswordStore.password(for: copy, service: service) == nil)
        await document.closeOnMain()
    }

    // MARK: - Open in New Window (#6 S4)

    /// "Open in New Window" is offered only where the view controller gives it a window to open in
    /// (iPad, multiple windows: `NestedArchiveWindow.isOffered`).
    @Test func openInNewWindowOfferedOnlyWithAHandler() async throws {
        let (state, folder) = try await openParent()
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(!state.offersOpenInNewWindow)
        state.openNestedArchiveInNewWindow = { _ in }
        #expect(state.offersOpenInNewWindow)
        await state.document.closeOnMain()
    }

    /// The copy goes to the new window, not over this archive.
    @Test func openInNewWindowHandsTheCopyToTheNewWindow() async throws {
        let (state, folder) = try await openParent()
        defer { try? FileManager.default.removeItem(at: folder) }
        var presented: [URL] = []
        var newWindow: [URL] = []
        state.openNestedArchive = { presented.append($0) }
        state.openNestedArchiveInNewWindow = { newWindow.append($0) }

        await state.openNested("dir/inner.zip", inNewWindow: true)

        #expect(presented.isEmpty)
        let copy = try #require(newWindow.first)
        #expect(newWindow.count == 1)
        #expect(NestedArchiveCopy.isCopy(copy))
        #expect(copy.lastPathComponent == "inner.zip")
        #expect(state.alert == nil)
        await state.document.closeOnMain()
    }

    /// No new window to open it in: nothing comes up, and the copy goes.
    @Test func openInNewWindowWithoutAHandlerRemovesTheCopy() async throws {
        let (state, folder) = try await openParent()
        defer { try? FileManager.default.removeItem(at: folder) }
        var presented: [URL] = []
        state.openNestedArchive = { presented.append($0) }

        await state.openNested("dir/inner.zip", inNewWindow: true)

        #expect(presented.isEmpty)
        try await waitUntil { (try? FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty) == true }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        await state.document.closeOnMain()
    }
}
