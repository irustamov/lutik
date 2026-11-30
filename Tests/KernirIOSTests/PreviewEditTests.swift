import Foundation
import QuickLook
import Testing
import UIKit
import KernirCore
@testable import Kernir

/// Edits made in the preview (#3 slice 6): Markup on an image or PDF, trimming a video. Part of the
/// serialized `OpenDocumentsTests`: they host the preview in a window of the app's scene.
extension OpenDocumentsTests {
    /// A preview of b.png between a.png and c.png over a new window's host, from `coordinator`; the
    /// extraction of `neverExtracted` never ends (its page stays blank). The caller removes `folder` and
    /// tears the window down.
    private func presentEditablePreview(_ coordinator: FilePreview.Coordinator, neverExtracted: String? = nil) async throws
        -> (preview: QLPreviewController, queue: PreviewQueue, folder: URL, window: UIWindow) {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("PreviewEdit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var urls: [String: URL] = [:]
        for name in ["a.png", "b.png", "c.png"] {
            urls[name] = folder.appendingPathComponent(name)
            try Data("original \(name)".utf8).write(to: try #require(urls[name]))
        }
        let listing = ["a.png", "b.png", "c.png"].map {
            ArchiveItem(path: "pics/" + $0, name: $0, isDirectory: false, size: 10, kind: "", modificationDate: nil,
                        isPendingAddition: false, children: nil)
        }
        let extracts = urls
        let queue = PreviewQueue(listing: listing, previewing: "pics/b.png", url: try #require(urls["b.png"]),
                                 extract: { path in
                                     if ArchiveEntry.name(of: path) == neverExtracted {
                                         try await Task.sleep(for: .seconds(600))
                                     }
                                     guard let url = extracts[ArchiveEntry.name(of: path)] else { throw CocoaError(.fileNoSuchFile) }
                                     return url
                                 })
        let host = UIViewController()
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.isHidden = false
        coordinator.refreshDelay = 3600
        coordinator.update(url: urls["b.png"], host: host, makeQueue: { queue })
        for _ in 0..<500 where (host.presentedViewController as? QLPreviewController)?.isBeingPresented != false {
            try await Task.sleep(for: .milliseconds(10))
        }
        let preview = try #require(host.presentedViewController as? QLPreviewController, "the preview never came up")
        return (preview, queue, folder, window)
    }

    /// A file ready on screen is edited as a copy while the archive takes edits; never while it doesn't
    /// (a read-only format), nor a blank page whose file isn't extracted yet.
    @Test(.timeLimit(.minutes(1))) func previewOffersEditingOnlyWhenTheArchiveTakesEdits() async throws {
        let coordinator = FilePreview.Coordinator()
        var editable = true
        coordinator.canEdit = { editable }
        let (preview, _, folder, window) = try await presentEditablePreview(coordinator, neverExtracted: "a.png")
        defer {
            coordinator.close()
            window.isHidden = true
            try? FileManager.default.removeItem(at: folder)
        }
        let source = try #require(preview.dataSource)
        let delegate = try #require(preview.delegate)
        let shown = source.previewController(preview, previewItemAt: 1)
        #expect(delegate.previewController?(preview, editingModeFor: shown) == .createCopy,
                "a writable archive's file should open Markup as a copy, never writing the previewed file")
        let blank = source.previewController(preview, previewItemAt: 0)
        #expect(blank.previewItemURL == nil, "a.png's extraction never ends")
        #expect(delegate.previewController?(preview, editingModeFor: blank) == .disabled, "a blank page")
        #expect(delegate.previewController?(preview, editingModeFor: FilePreview.Item(url: nil, title: "x", index: 0)) == .disabled)
        editable = false
        #expect(delegate.previewController?(preview, editingModeFor: shown) == .disabled, "a read-only archive")
    }

    /// Markup's Done hands back an edited copy: it goes in as one step "Update “b.png”" through the
    /// model, the preview stays on the item without a reload or refresh, and swiping back shows the edit.
    @Test(.timeLimit(.minutes(1))) func previewEditGoesInAsOneUpdateAndKeepsTheItem() async throws {
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        let entries = [ArchiveEntry(path: "pics/", isDirectory: true, size: nil, compressedSize: nil, modificationDate: nil)]
            + ["a.png", "b.png", "c.png"].map {
                ArchiveEntry(path: "pics/" + $0, isDirectory: false, size: 10, compressedSize: 10, modificationDate: nil)
            }
        let copies = FileManager.default.temporaryDirectory.appendingPathComponent("PreviewEditCopies-\(UUID().uuidString)")
        let model = ArchiveModel(reader: FakeReader(entries: entries), undoManager: undoManager,
                                 openedFiles: OpenedFiles(in: copies))
        defer {
            model.openedFiles.close()
            try? FileManager.default.removeItem(at: copies)
        }
        let coordinator = FilePreview.Coordinator()
        coordinator.canEdit = { true }
        var saves: [String] = []
        coordinator.saveEdit = { path, edited in
            saves.append(path)
            return { await model.updateFromPreview(path, edited: edited) }
        }
        let (preview, queue, folder, window) = try await presentEditablePreview(coordinator)
        defer {
            coordinator.close()
            window.isHidden = true
            try? FileManager.default.removeItem(at: folder)
        }
        let original = try #require(queue.url(at: 1))
        let markup = folder.appendingPathComponent("Markup-b.png")
        try Data("marked up".utf8).write(to: markup)
        let shown = try #require(preview.dataSource).previewController(preview, previewItemAt: 1)
        let refreshed = coordinator.refreshedIndexes

        undoManager.beginUndoGrouping()
        try #require(preview.delegate).previewController?(preview, didSaveEditedCopyOf: shown, at: markup)
        await coordinator.savingEdit?.value
        undoManager.endUndoGrouping()

        #expect(saves == ["pics/b.png"], "one update for the edited item")
        #expect(undoManager.undoActionName == "Update “b.png”")
        #expect(model.hasChanges && model.item(at: "pics/b.png")?.isPendingAddition == true)
        #expect(String(decoding: try Data(contentsOf: original), as: UTF8.self) == "original b.png",
                "the previewed file itself was written")
        let edited = try #require(queue.url(at: 1))
        let editedText = String(decoding: try Data(contentsOf: edited), as: UTF8.self)
        #expect(edited != original && editedText == "marked up")
        #expect(preview.currentPreviewItemIndex == 1, "the edited item should stay on screen")
        #expect(coordinator.refreshedIndexes == refreshed, "no refresh while Quick Look shows the edit")
        undoManager.undo()
        #expect(!model.hasChanges)
    }

    /// A model over a/b/c.png in pics/ whose opened copies live in `copies` (the caller closes and removes them).
    private func editableModel(copies: URL, undoManager: UndoManager = UndoManager()) -> ArchiveModel {
        let entries = [ArchiveEntry(path: "pics/", isDirectory: true, size: nil, compressedSize: nil, modificationDate: nil)]
            + ["a.png", "b.png", "c.png"].map {
                ArchiveEntry(path: "pics/" + $0, isDirectory: false, size: 10, compressedSize: 10, modificationDate: nil)
            }
        return ArchiveModel(reader: FakeReader(entries: entries), undoManager: undoManager,
                            openedFiles: OpenedFiles(in: copies))
    }

    /// Two edits of the same item, the second handed back while the first still goes in: both go in, one
    /// after the other, and the item's file is the newer edit's (not refused for reading the item as it was).
    @Test(.timeLimit(.minutes(1))) func previewEditsOfOneItemGoInInOrder() async throws {
        let copies = FileManager.default.temporaryDirectory.appendingPathComponent("PreviewEditCopies-\(UUID().uuidString)")
        let model = editableModel(copies: copies)
        defer {
            model.openedFiles.close()
            try? FileManager.default.removeItem(at: copies)
        }
        let coordinator = FilePreview.Coordinator()
        coordinator.canEdit = { true }
        var results: [Bool] = []
        coordinator.saveEdit = { path, edited in
            {
                let file = await model.updateFromPreview(path, edited: edited)
                results.append(file != nil)
                return file
            }
        }
        let (preview, queue, folder, window) = try await presentEditablePreview(coordinator)
        defer {
            coordinator.close()
            window.isHidden = true
            try? FileManager.default.removeItem(at: folder)
        }
        let first = folder.appendingPathComponent("Markup-1-b.png")
        let second = folder.appendingPathComponent("Markup-2-b.png")
        try Data("first edit".utf8).write(to: first)
        try Data("second edit".utf8).write(to: second)
        let shown = try #require(preview.dataSource).previewController(preview, previewItemAt: 1)
        let delegate = try #require(preview.delegate)

        delegate.previewController?(preview, didSaveEditedCopyOf: shown, at: first)
        delegate.previewController?(preview, didSaveEditedCopyOf: shown, at: second)
        await coordinator.savingEdit?.value

        #expect(results == [true, true], "the second edit was refused: it read the item as before the first")
        let edited = try #require(queue.url(at: 1))
        #expect(String(decoding: try Data(contentsOf: edited), as: UTF8.self) == "second edit",
                "the item's file should be the newer edit")
        #expect(model.hasChanges)
    }

    /// An edit refused once its snapshot is made (a save began, the item changed) changes nothing and leaves
    /// no snapshot behind. (A retire is checked before `mayGoIn`, so it can't be staged from there.)
    @Test(.timeLimit(.minutes(1))) func previewEditRefusedAfterTheSnapshotLeavesNothing() async throws {
        let edited = FileManager.default.temporaryDirectory.appendingPathComponent("PreviewEditRefused-\(UUID().uuidString).png")
        try Data("marked up".utf8).write(to: edited)
        defer { try? FileManager.default.removeItem(at: edited) }
        func snapshots(in copies: URL) -> [String] {
            (FileManager.default.enumerator(at: copies, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
                .filter { $0.lastPathComponent == "b.png" }.map(\.path)
        }
        // Each refusal with what becomes of b.png: kept as it was, or gone (removed, and the edit didn't put it back).
        let refusals: [(String, @MainActor (ArchiveModel) -> Bool, bGone: Bool)] = [
            ("a save began", { _ in false }, bGone: false),
            ("the item changed", { model in
                model.remove(["pics/b.png"])
                return true
            }, bGone: true),
        ]
        for (reason, mayGoIn, bGone) in refusals {
            let copies = FileManager.default.temporaryDirectory.appendingPathComponent("PreviewEditCopies-\(UUID().uuidString)")
            let model = editableModel(copies: copies)
            defer {
                model.openedFiles.close()
                try? FileManager.default.removeItem(at: copies)
            }
            var reached = false
            let file = await model.updateFromPreview("pics/b.png", edited: edited) {
                reached = true
                return mayGoIn(model)
            }
            #expect(reached, "\(reason): refused before its snapshot, mayGoIn never ran")
            #expect(file == nil, "\(reason): the edit went in")
            let b = model.item(at: "pics/b.png")
            if bGone {
                #expect(b == nil, "\(reason): the edit put b.png back")
            } else {
                #expect(b != nil && b?.isPendingAddition != true, "\(reason): b.png was replaced")
                #expect(!model.hasChanges, "\(reason): the archive has a change")
            }
            #expect(snapshots(in: copies).isEmpty, "\(reason): its snapshot was kept")
        }
    }

    /// A read-only archive (RAR) takes no edit from the preview: ScreenState refuses it before any snapshot.
    @Test(.timeLimit(.minutes(1))) func previewEditRefusedWhileTheArchiveTakesNoEdits() async throws {
        let url = try Fixture.copy("zip/deflate.zip")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let edited = url.deletingLastPathComponent().appendingPathComponent("edited")
        try Data("marked up".utf8).write(to: edited)
        ArchiveDocument.engine = FakeEngine(reader: { url in
            FakeReader(entries: FakeReader.sample().entries, format: .rar, url: url)
        }).engine
        let document = ArchiveDocument(fileURL: url)
        ArchiveDocument.engine = .live
        #expect(await document.openOnMain())
        // Nothing throws between open and close: no model is an issue, not a throw that leaks the document.
        let model = document.session.model
        #expect(model != nil, "the archive did not open")
        if let model {
            let state = ScreenState(document: document)
            let path = "README.md"
            #expect(model.item(at: path) != nil)
            #expect(!state.allowsEditing)
            #expect(await state.savePreviewEdit(path, edited: edited)() == nil)
            #expect(!model.hasChanges)
        }
        await document.closeOnMain()
    }

    /// The model is replaced (read again after a change elsewhere) between Markup's Done and the save running
    /// (after the edits before it): the edit is of the item as the old model had it, so nothing goes into the
    /// new one. (The replacement is set on the session by hand: the narrowest seam for "in between".)
    @Test(.timeLimit(.minutes(1))) func previewEditGoesOnlyIntoTheModelOpenWhenMarkupSaved() async throws {
        let url = try Fixture.copy("zip/deflate.zip")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let edited = url.deletingLastPathComponent().appendingPathComponent("edited")
        try Data("marked up".utf8).write(to: edited)
        ArchiveDocument.engine = FakeEngine(reader: { url in
            FakeReader(entries: FakeReader.sample().entries, format: .zip, url: url)
        }).engine
        let document = ArchiveDocument(fileURL: url)
        ArchiveDocument.engine = .live
        #expect(await document.openOnMain())
        let opened = document.session.model
        #expect(opened != nil, "the archive did not open")
        if let opened {
            let state = ScreenState(document: document)
            let path = "README.md"
            #expect(state.allowsEditing)
            let save = state.savePreviewEdit(path, edited: edited)
            let copies = FileManager.default.temporaryDirectory.appendingPathComponent("PreviewEditCopies-\(UUID().uuidString)")
            let replacement = ArchiveModel(reader: FakeReader(entries: FakeReader.sample().entries), undoManager: UndoManager(),
                                           openedFiles: OpenedFiles(in: copies))
            document.session.phase = .ready(replacement)
            #expect(state.model === replacement && state.allowsEditing)
            #expect(replacement.item(at: path) != nil)

            #expect(await save() == nil, "the edit went into the model that replaced the one Markup saved for")
            #expect(!replacement.hasChanges)
            #expect(replacement.item(at: path)?.isPendingAddition == false)
            #expect(!opened.hasChanges)

            document.session.phase = .ready(opened)
            replacement.openedFiles.close()
            try? FileManager.default.removeItem(at: copies)
        }
        await document.closeOnMain()
    }
}
