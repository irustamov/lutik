import Foundation
import Observation
import os
import Testing
import UIKit
import UniformTypeIdentifiers
import KernirCore
@testable import Kernir

/// Copy, Cut and Paste of archive items on iOS: what Copy and Cut put on the pasteboard, what a
/// paste does with it (`ArchivePaste.plan`), the gates, and the stock edit actions on the navigation controller.
/// Every test uses a pasteboard of its own (`UIPasteboard.withUniqueName()`), never the general one.
/// In `ScreenStateTests` for its `.serialized`: `ArchiveDocument.engine` and `ScreenState.pasteboard` are
/// process-wide test seams.
extension ScreenStateTests {
    /// Opens a copy of a ZIP fixture with a fake engine listing SampleArchive's entries (`format` as given).
    /// Once an earlier Copy's export folders are gone: until then no Copy starts.
    private func openForClipboard(format: ArchiveFormat = .zip, failure: ArchiveError? = nil,
                                  extractDelay: Duration = .zero,
                                  entries: [ArchiveEntry] = SampleArchive().entries) async throws -> ScreenState {
        await ScreenState.exportRemoval?.value
        let url = try Fixture.copy("zip/deflate.zip")
        ArchiveDocument.engine = FakeEngine(reader: { url in
            FakeReader(entries: entries, format: format, url: url, failure: failure,
                       extractDelay: extractDelay)
        }).engine
        defer { ArchiveDocument.engine = .live }
        let document = ArchiveDocument(fileURL: url)
        #expect(await document.openOnMain())
        #expect(document.session.model != nil)
        return ScreenState(document: document)
    }

    /// A pasteboard of the test's own, set as `ScreenState.pasteboard`; `endPasteboard` removes it.
    private func beginPasteboard() -> UIPasteboard {
        let pasteboard = UIPasteboard.withUniqueName()
        ScreenState.pasteboard = pasteboard
        return pasteboard
    }

    private func endPasteboard(_ pasteboard: UIPasteboard) {
        ScreenState.pasteboard = .general
        UIPasteboard.remove(withName: pasteboard.name)
        ArchiveClipboard.removeExports(in: FileManager.default.temporaryDirectory, keeping: nil)
    }

    /// The Kernir item on `pasteboard`, decoded; nil when there is none.
    private func clipboardItem(_ pasteboard: UIPasteboard) async -> ArchiveClipboard? {
        guard let provider = pasteboard.itemProviders.first(where: {
            $0.registeredTypeIdentifiers.contains(ArchiveClipboard.typeIdentifier)
        }) else { return nil }
        let data = await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
            Self.loadItemData(provider) { continuation.resume(returning: $0) }
        }
        return data.flatMap(ArchiveClipboard.decoded)
    }

    /// Polls until `condition` holds, for up to about five seconds.
    private func waitForClipboard(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// This process's Copy export folders, by name.
    private func exportFolders() -> Set<String> {
        let parent = ArchiveClipboard.exportParent(in: FileManager.default.temporaryDirectory)
        return Set((try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? [])
    }

    /// Whether reading `value` is invalidated by `change` (Observation, as SwiftUI sees it).
    private func invalidates(_ value: () -> Bool, by change: () async throws -> Void) async throws -> Bool {
        let changed = OSAllocatedUnfairLock(initialState: false)
        _ = withObservationTracking({ value() }, onChange: { changed.withLock { $0 = true } })
        try await change()
        try await waitForClipboard { changed.withLock { $0 } }
        return changed.withLock { $0 }
    }

    private nonisolated static func loadItemData(_ provider: NSItemProvider, _ done: @escaping @Sendable (Data?) -> Void) {
        _ = provider.loadDataRepresentation(forTypeIdentifier: ArchiveClipboard.typeIdentifier) { data, _ in done(data) }
    }

    /// A provider with the Kernir item `data` only. Nonisolated: UIKit calls the handler off main.
    private nonisolated static func itemProvider(_ data: Data) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: ArchiveClipboard.typeIdentifier, visibility: .all) {
            completion in
            completion(data, nil)
            return nil
        }
        return provider
    }

    /// A provider with `url` as a file of `type` and no name, as a text file copied in Files. Nonisolated: UIKit
    /// calls the handler off main.
    private nonisolated static func unnamedFileProvider(_ url: URL, type: String) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.registerFileRepresentation(forTypeIdentifier: type, fileOptions: [], visibility: .all) { completion in
            completion(url, false, nil)
            return nil
        }
        return provider
    }

    // MARK: - Copy and Cut

    /// Copy puts one file provider per copy, named as the item, then the Kernir item as an item of its own:
    /// the system paste control (PasteButton) hands over one type per item.
    @Test func clipboardCopyPutsFileProvidersAndItem() async throws {
        let pasteboard = beginPasteboard()
        defer { endPasteboard(pasteboard) }
        let state = try await openForClipboard()

        #expect(await state.copy(["README.md", "src/main.swift"]))

        #expect(pasteboard.numberOfItems == 3)
        let providers = pasteboard.itemProviders
        #expect(providers.map(\.suggestedName) == ["README.md", "main.swift", nil])
        #expect(!providers[0].registeredTypeIdentifiers.contains(ArchiveClipboard.typeIdentifier))
        #expect(!providers[1].registeredTypeIdentifiers.contains(ArchiveClipboard.typeIdentifier))
        #expect(providers[2].registeredTypeIdentifiers == [ArchiveClipboard.typeIdentifier])
        #expect(providers.prefix(2).allSatisfy { DroppedItem.fileType(of: $0) != nil })
        let item = try #require(await clipboardItem(pasteboard))
        #expect(item == ArchiveClipboard(source: state.dragSourceID, operation: .copy,
                                         paths: ["README.md", "src/main.swift"], names: ["README.md", "main.swift"]))
        #expect(state.alert == nil)
        await state.document.closeOnMain()
    }

    /// Cut puts the Kernir item only: no file.
    @Test func clipboardCutPutsItemOnly() async throws {
        let pasteboard = beginPasteboard()
        defer { endPasteboard(pasteboard) }
        let state = try await openForClipboard()

        state.cut(["README.md"])

        #expect(pasteboard.numberOfItems == 1)
        #expect(pasteboard.itemProviders.first?.registeredTypeIdentifiers == [ArchiveClipboard.typeIdentifier])
        #expect(await clipboardItem(pasteboard) == ArchiveClipboard(source: state.dragSourceID, operation: .cut,
                                                                    paths: ["README.md"]))
        await state.document.closeOnMain()
    }

    /// A failed Copy leaves the pasteboard as it was and says why.
    @Test func clipboardFailedCopyKeepsPasteboard() async throws {
        let pasteboard = beginPasteboard()
        defer { endPasteboard(pasteboard) }
        pasteboard.string = "kept"
        let state = try await openForClipboard(failure: .io(""))

        #expect(!(await state.copy(["README.md"])))

        #expect(pasteboard.string == "kept")
        #expect(await clipboardItem(pasteboard) == nil)
        #expect(state.alert?.title == "Couldn't Copy")
        await state.document.closeOnMain()
    }

    /// The copies are link-swept before they reach the pasteboard: an item that is a symlink out is dropped.
    @Test func clipboardCopySanitizesLinks() async throws {
        let pasteboard = beginPasteboard()
        defer { endPasteboard(pasteboard) }
        let secret = try outsideSecret()
        defer { try? FileManager.default.removeItem(at: secret.deletingLastPathComponent()) }
        let archive = try linkArchive([
            (path: "photo.jpg", text: nil, link: secret.path),
            (path: "a.txt", text: "A", link: nil),
        ])
        defer { try? FileManager.default.removeItem(at: archive.deletingLastPathComponent()) }
        let state = try await openLive(at: archive)
        await ScreenState.exportRemoval?.value

        #expect(await state.copy(["photo.jpg", "a.txt"]))

        #expect(pasteboard.itemProviders.compactMap(\.suggestedName) == ["a.txt"])
        #expect(try String(contentsOf: secret, encoding: .utf8) == "the user's own secret")
        await state.document.closeOnMain()
    }

    /// A read-only archive copies (it extracts) but neither cuts nor pastes.
    @Test func clipboardReadOnlyCopiesOnly() async throws {
        let pasteboard = beginPasteboard()
        defer { endPasteboard(pasteboard) }
        let rar = try await openForClipboard(format: .rar)
        #expect(rar.canCopy(["README.md"]))
        #expect(!rar.canCut(["README.md"]))

        #expect(await rar.copy(["README.md"]))
        #expect(pasteboard.numberOfItems == 2)
        #expect(!rar.canPaste)
        rar.cut(["README.md"])
        #expect(await clipboardItem(pasteboard)?.operation == .copy)
        #expect(await rar.paste(into: "") == nil)
        await rar.document.closeOnMain()
    }

    // MARK: - Paste

    /// A copy pasted in another archive adds the copies; in its own archive, into another folder, too.
    @Test func clipboardPasteCopyAdds() async throws {
        let pasteboard = beginPasteboard()
        defer { endPasteboard(pasteboard) }
        let source = try await openForClipboard()
        let target = try await openForClipboard()
        #expect(await source.copy(["README.md"]))

        #expect(await target.paste(into: "assets") == .add(into: "assets"))
        #expect(target.model?.item(at: "assets/README.md") != nil)
        #expect(target.alert == nil)

        #expect(await source.paste(into: "src") == .add(into: "src"), "same document, another folder")
        #expect(source.model?.item(at: "src/README.md") != nil)
        #expect(source.alert == nil)
        await source.document.closeOnMain()
        await target.document.closeOnMain()
    }

    /// A copied folder goes on the pasteboard as a folder and pastes with its whole subtree: in another
    /// archive, and in its own archive into another folder.
    @Test func clipboardPasteCopiedFolderAdds() async throws {
        let pasteboard = beginPasteboard()
        defer { endPasteboard(pasteboard) }
        let source = try await openForClipboard()
        let target = try await openForClipboard()
        #expect(await source.copy(["src", "README.md"]))
        #expect(pasteboard.itemProviders.allSatisfy { DroppedItem.fileType(of: $0) != nil })

        #expect(await target.paste(into: "assets") == .add(into: "assets"))
        #expect(target.model?.item(at: "assets/src/main.swift") != nil)
        #expect(target.model?.item(at: "assets/src/utils.swift") != nil)
        #expect(target.model?.item(at: "assets/README.md") != nil)
        #expect(target.alert == nil)

        #expect(await source.paste(into: "assets") == .add(into: "assets"), "same document, another folder")
        #expect(source.model?.item(at: "assets/src/main.swift") != nil)
        #expect(source.model?.item(at: "assets/src/utils.swift") != nil)
        #expect(source.alert == nil)
        await source.document.closeOnMain()
        await target.document.closeOnMain()
    }

    /// A copy pasted into the folder it came from is refused, in one alert.
    @Test func clipboardPasteCopyIntoSameFolderRefused() async throws {
        let pasteboard = beginPasteboard()
        defer { endPasteboard(pasteboard) }
        let state = try await openForClipboard()
        #expect(await state.copy(["README.md"]))

        #expect(await state.paste(into: "") == .refuse(.sameFolder(["README.md"])))
        #expect(state.alert?.title == ArchivePaste.refusalTitle)
        await state.document.closeOnMain()
    }

    /// A cut pasted in its own archive moves the items and is used up: the pasteboard is cleared, a second
    /// paste does nothing.
    @Test func clipboardPasteCutMoves() async throws {
        let pasteboard = beginPasteboard()
        defer { endPasteboard(pasteboard) }
        let state = try await openForClipboard()
        state.cut(["README.md"])

        #expect(await state.paste(into: "src") == .move(["README.md"], into: "src"))
        #expect(state.model?.item(at: "src/README.md") != nil)
        #expect(state.model?.item(at: "README.md") == nil)
        #expect(state.alert == nil)
        #expect(pasteboard.numberOfItems == 0)
        #expect(await state.paste(into: "assets") == nil)
        await state.document.closeOnMain()
    }

    /// A cut pasted in another archive is refused (copy instead), and stays on the pasteboard.
    @Test func clipboardPasteCutElsewhereRefused() async throws {
        let pasteboard = beginPasteboard()
        defer { endPasteboard(pasteboard) }
        let source = try await openForClipboard()
        let target = try await openForClipboard()
        source.cut(["README.md"])

        #expect(await target.paste(into: "") == .refuse(.cutElsewhere))
        #expect(target.alert?.title == ArchivePaste.refusalTitle)
        #expect(source.model?.item(at: "README.md") != nil)
        #expect(pasteboard.numberOfItems == 1)
        await source.document.closeOnMain()
        await target.document.closeOnMain()
    }

    // MARK: - Empty space

    /// A long press on the list's empty space shows ＋'s Paste, gated as ＋ is: no menu while ＋ is off
    /// (`canAdd`: read-only, saving), Paste off until the pasteboard holds something, in Select mode too.
    @Test func clipboardEmptySpaceMenuMatchesAddPaste() async throws {
        let pasteboard = beginPasteboard()
        defer { endPasteboard(pasteboard) }
        let state = try await openForClipboard()

        let empty = try #require(ArchiveEmptySpaceMenu.menu(for: state, into: ""))
        #expect(empty.children.count == 1)
        let emptyPaste = try #require(empty.children.first as? UICommand)
        #expect(emptyPaste.title == "Paste")
        #expect(emptyPaste.action == #selector(UIResponderStandardEditActions.paste(_:)),
                "the system's paste command: UIKit hands the items over, no paste prompt")
        #expect(emptyPaste.image != nil, "doc.on.clipboard, as ＋ > Paste")
        #expect(emptyPaste.attributes.contains(.disabled), "empty pasteboard, as ＋ > Paste")

        #expect(await state.copy(["README.md"]))
        let ready = try #require(ArchiveEmptySpaceMenu.menu(for: state, into: "")?.children.first as? UICommand)
        #expect(!ready.attributes.contains(.disabled))
        state.isSelecting = true
        state.selection = ["README.md"]
        let selecting = try #require(ArchiveEmptySpaceMenu.menu(for: state, into: "")?.children.first as? UICommand)
        #expect(!selecting.attributes.contains(.disabled), "＋ > Paste works in Select mode too")
        state.isSelecting = false

        state.session.saveFraction = 0.5
        #expect(ArchiveEmptySpaceMenu.menu(for: state, into: "") == nil, "＋ is off while a save runs")
        state.session.saveFraction = nil
        await state.document.closeOnMain()

        let rar = try await openForClipboard(format: .rar)
        #expect(ArchiveEmptySpaceMenu.menu(for: rar, into: "") == nil, "read-only: no ＋")
        await rar.document.closeOnMain()
    }

    /// The system paste control (PasteButton) hands over one provider per item, with no name: an internal
    /// Copy's files are named from the Kernir item's paths, as copied.
    @Test func clipboardPasteNamesUnnamedCopiesFromItem() async throws {
        let pasteboard = beginPasteboard()
        defer { endPasteboard(pasteboard) }
        let source = try await openForClipboard()
        let target = try await openForClipboard()
        #expect(await source.copy(["README.md", "src/main.swift"]))
        let providers = pasteboard.itemProviders
        for provider in providers { provider.suggestedName = nil }

        #expect(await target.paste(providers, into: "assets") == .add(into: "assets"))
        #expect(target.model?.item(at: "assets/README.md") != nil)
        #expect(target.model?.item(at: "assets/main.swift") != nil)
        #expect(target.alert == nil)
        await source.document.closeOnMain()
        await target.document.closeOnMain()
    }

    /// A Copy whose export dropped an item (a symlink out) hands over fewer files than the item has paths: the
    /// item carries the exported names, so the unnamed copies are still named right.
    @Test func clipboardPasteNamesCopiesAfterDroppedLink() async throws {
        let pasteboard = beginPasteboard()
        defer { endPasteboard(pasteboard) }
        let secret = try outsideSecret()
        defer { try? FileManager.default.removeItem(at: secret.deletingLastPathComponent()) }
        let archive = try linkArchive([
            (path: "photo.jpg", text: nil, link: secret.path),
            (path: "a.txt", text: "A", link: nil),
        ])
        defer { try? FileManager.default.removeItem(at: archive.deletingLastPathComponent()) }
        let source = try await openLive(at: archive)
        await ScreenState.exportRemoval?.value
        let target = try await openForClipboard()
        #expect(await source.copy(["photo.jpg", "a.txt"]))
        let providers = pasteboard.itemProviders
        #expect(providers.count == 2)
        let item = try #require(await clipboardItem(pasteboard))
        #expect(item.paths == ["photo.jpg", "a.txt"])
        #expect(item.names == ["a.txt"])
        // The system paste control hands over the file with no name; rebuilt here without `public.file-url`
        // (which counts as a name), so that only the item's names name it: the old code pasted "Pasted Text.txt".
        let carrier = try #require(providers.first { $0.registeredTypeIdentifiers.contains(ArchiveClipboard.typeIdentifier) })
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).txt")
        try Data("A".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let unnamed = Self.unnamedFileProvider(file, type: "public.plain-text")
        #expect(!unnamed.registeredTypeIdentifiers.contains(UTType.fileURL.identifier))
        #expect((unnamed.suggestedName ?? "").isEmpty)
        let before = Set((target.model?.children(of: "assets") ?? []).map(\.name))

        #expect(await target.paste([unnamed, carrier], into: "assets") == .add(into: "assets"))
        #expect(target.model?.item(at: "assets/a.txt") != nil)
        #expect(target.model?.item(at: "assets/Pasted Text.txt") == nil)
        let added = Set((target.model?.children(of: "assets") ?? []).map(\.name)).subtracting(before)
        #expect(added == ["a.txt"])
        #expect(target.alert == nil)
        await source.document.closeOnMain()
        await target.document.closeOnMain()
    }

    /// One Copy of two same-named files from different folders, pasted with no names (the system paste
    /// control): both are added, "x.txt" and "x 2.txt", neither replaces the other.
    @Test func clipboardPasteNamesSameNamedCopiesApart() async throws {
        let pasteboard = beginPasteboard()
        defer { endPasteboard(pasteboard) }
        let entries = ["a", "a/x.txt", "b", "b/x.txt"].map {
            ArchiveEntry(path: $0, isDirectory: !$0.hasSuffix(".txt"), size: $0.hasSuffix(".txt") ? 3 : nil,
                         compressedSize: $0.hasSuffix(".txt") ? 3 : nil, modificationDate: nil)
        }
        let source = try await openForClipboard(entries: entries)
        let target = try await openForClipboard()
        #expect(await source.copy(["a/x.txt", "b/x.txt"]))
        let providers = pasteboard.itemProviders
        for provider in providers { provider.suggestedName = nil }

        #expect(await target.paste(providers, into: "assets") == .add(into: "assets"))
        #expect(target.model?.item(at: "assets/x.txt") != nil)
        #expect(target.model?.item(at: "assets/x 2.txt") != nil)
        #expect(target.pendingReplacement == nil)
        #expect(target.alert == nil)
        await source.document.closeOnMain()
        await target.document.closeOnMain()
    }

    /// ＋'s system paste control takes the Lutik item, files and folders; the app declares the Lutik item's
    /// type, or the control never enables for an internal Cut.
    @Test func clipboardPasteControlTypes() throws {
        let item = try #require(UTType(ArchiveClipboard.typeIdentifier))
        #expect(item.isDeclared)
        #expect(ScreenState.pasteContentTypes == [item, .data, .directory])
    }

    /// ＋ > Paste, the empty-space Paste and ⌘V all start `paste(_:into:)` on the folder on screen.
    @Test func clipboardStartPastePastesIntoFolder() async throws {
        let pasteboard = beginPasteboard()
        defer { endPasteboard(pasteboard) }
        let source = try await openForClipboard()
        let target = try await openForClipboard()
        #expect(await source.copy(["README.md"]))

        #expect(await target.startPaste(pasteboard.itemProviders, into: "assets").value == .add(into: "assets"))
        #expect(target.model?.item(at: "assets/README.md") != nil)
        #expect(target.alert == nil)
        await source.document.closeOnMain()
        await target.document.closeOnMain()
    }

    // MARK: - Commands

    /// The stock Copy, Cut and Paste (⌘C, ⌘X, ⌘V) on the Select-mode selection, as Delete; Paste into the
    /// folder on screen once the pasteboard holds something. None while a save runs, nor with no document.
    @Test func clipboardCommandsValidate() async throws {
        let pasteboard = beginPasteboard()
        defer { endPasteboard(pasteboard) }
        let state = try await openForClipboard()
        let navigation = ArchiveNavigationController(rootViewController: UIViewController())
        navigation.screenState = state
        let copy = #selector(UIResponderStandardEditActions.copy(_:))
        let cut = #selector(UIResponderStandardEditActions.cut(_:))
        let paste = #selector(UIResponderStandardEditActions.paste(_:))

        #expect(!navigation.canPerformAction(copy, withSender: nil), "no selection outside Select mode")
        #expect(!navigation.canPerformAction(cut, withSender: nil))
        #expect(!navigation.canPerformAction(paste, withSender: nil), "empty pasteboard")
        state.isSelecting = true
        state.selection = ["README.md", "src", "src/main.swift"]
        #expect(navigation.canPerformAction(copy, withSender: nil))
        #expect(navigation.canPerformAction(cut, withSender: nil))

        navigation.cut(nil)
        #expect(await clipboardItem(pasteboard)?.paths == ["README.md", "src"])
        #expect(navigation.canPerformAction(paste, withSender: nil))

        state.session.saveFraction = 0.5
        #expect(!navigation.canPerformAction(copy, withSender: nil), "the copies would be dropped at the end")
        #expect(!navigation.canPerformAction(cut, withSender: nil))
        #expect(!navigation.canPerformAction(paste, withSender: nil))
        state.session.saveFraction = nil

        let none = ArchiveNavigationController(rootViewController: UIViewController())
        #expect(!none.canPerformAction(copy, withSender: nil))
        #expect(!none.canPerformAction(cut, withSender: nil))
        #expect(!none.canPerformAction(paste, withSender: nil))
        await state.document.closeOnMain()
    }

    /// ⌘V goes through the system's paste path: the controller takes the Lutik item and any file
    /// (`pasteConfiguration`), and pastes the items UIKit hands over into the folder on screen.
    @Test func clipboardCommandPastePastesHandedOverItems() async throws {
        let pasteboard = beginPasteboard()
        defer { endPasteboard(pasteboard) }
        let source = try await openForClipboard()
        let target = try await openForClipboard()
        let navigation = ArchiveNavigationController(rootViewController: UIViewController())
        navigation.screenState = target
        navigation.loadViewIfNeeded()
        let types = try #require(navigation.pasteConfiguration?.acceptableTypeIdentifiers)
        #expect(types.contains(ArchiveClipboard.typeIdentifier))
        #expect(types.contains(UTType.item.identifier))
        #expect(navigation.pasteItems(pasteboard.itemProviders) == nil, "empty pasteboard")

        #expect(await source.copy(["src/main.swift"]))
        let task = try #require(navigation.pasteItems(pasteboard.itemProviders))
        #expect(await task.value == .add(into: ""))
        #expect(target.model?.item(at: "main.swift") != nil)
        #expect(target.alert == nil)
        await source.document.closeOnMain()
        await target.document.closeOnMain()
    }

    /// Copy's and Paste's commands stay off while the search field or the name alert (Rename, New Folder) is
    /// up: its text field declines Copy and Cut with only a caret, and they would land here.
    @Test func clipboardCommandsOffWhileEnteringText() async throws {
        let pasteboard = beginPasteboard()
        defer { endPasteboard(pasteboard) }
        let state = try await openForClipboard()
        let navigation = ArchiveNavigationController(rootViewController: UIViewController())
        navigation.screenState = state
        let actions = [#selector(UIResponderStandardEditActions.copy(_:)),
                       #selector(UIResponderStandardEditActions.cut(_:)),
                       #selector(UIResponderStandardEditActions.paste(_:))]
        state.isSelecting = true
        state.selection = ["README.md"]
        state.cut(["brief.pdf"])
        #expect(actions.allSatisfy { navigation.canPerformAction($0, withSender: nil) })

        state.isSearchPresented = true
        #expect(actions.allSatisfy { !navigation.canPerformAction($0, withSender: nil) }, "search")
        navigation.cut(nil)
        #expect(await clipboardItem(pasteboard)?.paths == ["brief.pdf"])
        state.isSearchPresented = false

        state.beginRename("README.md")
        #expect(state.renameRequest != nil)
        #expect(actions.allSatisfy { !navigation.canPerformAction($0, withSender: nil) }, "rename")
        navigation.cut(nil)
        #expect(await clipboardItem(pasteboard)?.paths == ["brief.pdf"])
        state.renameRequest = nil

        state.newFolder(in: "")
        #expect(state.renameRequest?.isNewFolder == true)
        #expect(actions.allSatisfy { !navigation.canPerformAction($0, withSender: nil) }, "new folder")
        state.renameRequest = nil
        await state.document.closeOnMain()
    }

    /// The stock Copy and Paste actions: ⌘C copies the selection, ⌘V pastes the items UIKit hands over
    /// (`paste(itemProviders:)`) into the folder on screen.
    @Test func clipboardCopyAndPasteActions() async throws {
        let pasteboard = beginPasteboard()
        defer { endPasteboard(pasteboard) }
        let source = try await openForClipboard()
        let target = try await openForClipboard()
        let from = ArchiveNavigationController(rootViewController: UIViewController())
        from.screenState = source
        let into = ArchiveNavigationController(rootViewController: UIViewController())
        into.screenState = target
        source.isSelecting = true
        source.selection = ["src/main.swift"]

        from.copy(nil)
        try await waitForClipboard { pasteboard.numberOfItems == 2 }
        #expect(await clipboardItem(pasteboard)?.paths == ["src/main.swift"])

        into.paste(itemProviders: pasteboard.itemProviders)
        try await waitForClipboard { target.model?.item(at: "main.swift") != nil }
        #expect(target.model?.item(at: "main.swift") != nil)
        #expect(target.alert == nil)
        await source.document.closeOnMain()
        await target.document.closeOnMain()
    }

    /// Paste reads the pasteboard's types only, so SwiftUI is told when they may have changed: a pasteboard
    /// change, coming back to the foreground or active, a Copy in another window.
    @Test func clipboardGatesObserveChanges() async throws {
        let pasteboard = beginPasteboard()
        defer { endPasteboard(pasteboard) }
        let state = try await openForClipboard()
        let other = try await openForClipboard()
        #expect(!state.canPaste)

        let changed = try await invalidates({ state.canPaste }) {
            pasteboard.setItemProviders([NSItemProvider(object: "x.txt" as NSString)], localOnly: true, expirationDate: nil)
            NotificationCenter.default.post(name: UIPasteboard.changedNotification, object: pasteboard)
        }
        #expect(changed, "a pasteboard change")
        let file = try Fixture.copy("zip/deflate.zip")
        defer { try? FileManager.default.removeItem(at: file) }
        let provider = try #require(NSItemProvider(contentsOf: file))
        let active = try await invalidates({ state.canPaste }) {
            pasteboard.setItemProviders([provider], localOnly: true, expirationDate: nil)
            NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        }
        #expect(active, "back active")
        #expect(state.canPaste, "a file, written elsewhere")
        let copied = try await invalidates({ state.canCopy(["README.md"]) }) {
            _ = await other.copy(["README.md"])
        }
        #expect(copied, "a Copy in another window")
        await state.document.closeOnMain()
        await other.document.closeOnMain()
    }

    /// Paste is on for the Kernir item or a file, not for a text snippet; types only.
    @Test func clipboardPasteNeedsFileOrItem() async throws {
        let pasteboard = beginPasteboard()
        defer { endPasteboard(pasteboard) }
        let state = try await openForClipboard()
        pasteboard.string = "just text"
        #expect(!state.canPaste)
        #expect(await state.paste(into: "") == nil)

        state.cut(["README.md"])
        #expect(state.canPaste)
        await state.document.closeOnMain()
    }

    /// A text file copied in Files lists its own type only (no file URL, no name in the metadata): it counts
    /// as a file. Beside `public.utf8-plain-text` (what a text snippet writes) it doesn't.
    @Test func clipboardPasteTextFileTypes() async throws {
        let pasteboard = beginPasteboard()
        defer { endPasteboard(pasteboard) }
        let state = try await openForClipboard()
        func fileProvider(_ type: String) -> NSItemProvider {
            let provider = NSItemProvider()
            provider.registerFileRepresentation(forTypeIdentifier: type, fileOptions: [], visibility: .all) {
                completion in
                completion(nil, false, CocoaError(.fileNoSuchFile))
                return nil
            }
            return provider
        }
        for type in ["public.plain-text", "public.json", "public.comma-separated-values-text", "public.html"] {
            pasteboard.setItemProviders([fileProvider(type)], localOnly: true, expirationDate: nil)
            #expect(state.canPaste, "\(type)")
        }

        let snippet = fileProvider("public.plain-text")
        snippet.registerDataRepresentation(forTypeIdentifier: "public.utf8-plain-text", visibility: .all) {
            completion in
            completion(Data("x".utf8), nil)
            return nil
        }
        pasteboard.setItemProviders([snippet], localOnly: true, expirationDate: nil)
        #expect(!state.canPaste)
        await state.document.closeOnMain()
    }

    /// Paste follows its gate (`pastedFileType`): unnamed text files paste as files, named "Pasted Text" with
    /// their type's extension, numbered when there are several.
    @Test func clipboardPasteUnnamedTextFileAdds() async throws {
        let pasteboard = beginPasteboard()
        defer { endPasteboard(pasteboard) }
        let state = try await openForClipboard()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).txt")
        try Data("pasted".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        pasteboard.setItemProviders([Self.unnamedFileProvider(file, type: "public.plain-text"),
                                     Self.unnamedFileProvider(file, type: "public.plain-text")],
                                    localOnly: true, expirationDate: nil)
        #expect(state.canPaste)

        #expect(await state.paste(into: "src") == .add(into: "src"))
        #expect(state.model?.item(at: "src/Pasted Text.txt") != nil)
        #expect(state.model?.item(at: "src/Pasted Text 2.txt") != nil)
        #expect(state.alert == nil)
        await state.document.closeOnMain()
    }

    /// The gate saw something to paste but Paste found nothing (a Kernir Copy item without its files): one alert.
    @Test func clipboardPasteNothingAlerts() async throws {
        let pasteboard = beginPasteboard()
        defer { endPasteboard(pasteboard) }
        let state = try await openForClipboard()
        let item = ArchiveClipboard(source: state.dragSourceID, operation: .copy, paths: ["README.md"])
        pasteboard.setItemProviders([Self.itemProvider(item.encoded())], localOnly: true, expirationDate: nil)
        #expect(state.canPaste)

        #expect(await state.paste(into: "src") == nil)
        #expect(state.alert?.title == "Couldn't Paste")
        #expect(state.alert?.message == ScreenState.nothingToPasteMessage)
        #expect(state.model?.item(at: "src/README.md") == nil)
        await state.document.closeOnMain()
    }

    /// An image copied in Photos or Safari is image data with no file and no name: it pastes as a file named
    /// "Image" with its type's extension, numbered when there are several.
    @Test func clipboardPasteImageDataAdds() async throws {
        let pasteboard = beginPasteboard()
        defer { endPasteboard(pasteboard) }
        let state = try await openForClipboard()
        let size = CGSize(width: 4, height: 4)
        let jpeg = try #require(UIGraphicsImageRenderer(size: size).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }.jpegData(compressionQuality: 0.8))
        pasteboard.setItems([["public.jpeg": jpeg], ["public.jpeg": jpeg]], options: [:])
        #expect(state.canPaste)

        #expect(await state.paste(into: "src") == .add(into: "src"))
        #expect(state.model?.item(at: "src/Image.jpeg") != nil)
        #expect(state.model?.item(at: "src/Image 2.jpeg") != nil)
        #expect(state.alert == nil)

        // `UIPasteboard.image`: the archived UIImage is no file, the PNG beside it is.
        pasteboard.image = UIImage(data: jpeg)
        #expect(await state.paste(into: "assets") == .add(into: "assets"))
        #expect(state.model?.item(at: "assets/Image.png") != nil)
        #expect(state.alert == nil)
        await state.document.closeOnMain()
    }

    /// Unnamed data from another app that is neither an image nor text (a PDF) pastes as "Pasted Item" with its
    /// type's extension, numbered when there are several; a type with no extension adds none. The name is final:
    /// the system's temporary file, whatever extension it has, adds nothing (`DroppedItem.name(exact:)`).
    @Test func clipboardPasteUnnamedOtherDataAdds() async throws {
        let pasteboard = beginPasteboard()
        defer { endPasteboard(pasteboard) }
        let state = try await openForClipboard()
        let pdf = Data("%PDF-1.4\n%%EOF\n".utf8)
        pasteboard.setItems([["com.adobe.pdf": pdf], ["com.adobe.pdf": pdf], ["public.data": pdf]],
                            options: [:])
        #expect(state.canPaste)

        #expect(ScreenState.pastedItemName("com.adobe.pdf") == "Pasted Item.pdf")
        #expect(ScreenState.pastedItemName("public.data") == "Pasted Item")
        #expect(await state.paste(into: "src") == .add(into: "src"))
        #expect(state.model?.item(at: "src/Pasted Item.pdf") != nil)
        #expect(state.model?.item(at: "src/Pasted Item 2.pdf") != nil)
        #expect(state.model?.item(at: "src/Pasted Item") != nil)
        #expect(state.alert == nil)
        await state.document.closeOnMain()
    }

    /// A folder with no name (the system paste control hands none over) keeps the name it is received under: it
    /// is no "Pasted Item".
    @Test func clipboardPasteUnnamedFolderKeepsReceivedName() async throws {
        let pasteboard = beginPasteboard()
        defer { endPasteboard(pasteboard) }
        let state = try await openForClipboard()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PasteFolder-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: folder.appendingPathComponent("inside.txt"))
        defer { try? FileManager.default.removeItem(at: folder) }
        let provider = Self.unnamedFileProvider(folder, type: UTType.folder.identifier)
        #expect((provider.suggestedName ?? "").isEmpty)
        // Paste's gate reads the pasteboard: the provider is on it, as the system paste control finds it there.
        pasteboard.setItemProviders([provider], localOnly: true, expirationDate: nil)
        #expect(state.canPaste)
        let before = Set((state.model?.children(of: "src") ?? []).map(\.name))

        #expect(await state.paste([provider], into: "src") == .add(into: "src"))
        let added = Set((state.model?.children(of: "src") ?? []).map(\.name)).subtracting(before)
        #expect(added.count == 1)
        #expect(!added.contains { $0.hasPrefix("Pasted Item") }, "\(added)")
        #expect(state.alert == nil)
        await state.document.closeOnMain()
    }

    /// A provider that carries `public.file-url` has a name to recover: it isn't renamed "Pasted Item".
    @Test func clipboardPasteFileURLProviderKeepsItsName() async throws {
        let pasteboard = beginPasteboard()
        defer { endPasteboard(pasteboard) }
        let state = try await openForClipboard()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("Named-\(UUID().uuidString).bin")
        try Data([1, 2, 3]).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let provider = Self.unnamedFileProvider(file, type: "public.data")
        provider.registerDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier, visibility: .all) { completion in
            completion(Data(file.absoluteString.utf8), nil)
            return nil
        }
        #expect((provider.suggestedName ?? "").isEmpty)
        // Paste's gate reads the pasteboard: the provider is on it, as the system paste control finds it there.
        pasteboard.setItemProviders([provider], localOnly: true, expirationDate: nil)
        #expect(state.canPaste)
        let before = Set((state.model?.children(of: "src") ?? []).map(\.name))

        #expect(await state.paste([provider], into: "src") == .add(into: "src"))
        let added = Set((state.model?.children(of: "src") ?? []).map(\.name)).subtracting(before)
        #expect(added.count == 1)
        #expect(!added.contains { $0.hasPrefix("Pasted Item") }, "\(added)")
        #expect(state.alert == nil)
        await state.document.closeOnMain()
    }

    /// A Copy with fewer files handed over than names (the system dropped one) names none from the item, and the
    /// files that came keep the names they are received under: they are no "Pasted Item".
    @Test func clipboardPasteCopyFilesKeepNamesOnCountMismatch() async throws {
        let pasteboard = beginPasteboard()
        defer { endPasteboard(pasteboard) }
        let source = try await openForClipboard()
        let target = try await openForClipboard()
        #expect(await source.copy(["README.md", "src/main.swift"]))
        let carrier = try #require(pasteboard.itemProviders.first {
            $0.registeredTypeIdentifiers.contains(ArchiveClipboard.typeIdentifier)
        })
        let item = try #require(await clipboardItem(pasteboard))
        #expect(item.names.count == 2)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("Exported-\(UUID().uuidString).png")
        try Data([1, 2, 3]).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        // An image: the Copy's own file keeps its exported name, it is no "Image.png" (the pasteboard-image default).
        let lone = Self.unnamedFileProvider(file, type: "public.png")
        let before = Set((target.model?.children(of: "assets") ?? []).map(\.name))

        #expect(await target.paste([lone, carrier], into: "assets") == .add(into: "assets"))
        let added = Set((target.model?.children(of: "assets") ?? []).map(\.name)).subtracting(before)
        #expect(added.count == 1)
        #expect(!added.contains { $0.hasPrefix("Pasted Item") }, "\(added)")
        #expect(!added.contains { $0.hasPrefix("Image") }, "\(added)")
        #expect(target.alert == nil)
        await source.document.closeOnMain()
        await target.document.closeOnMain()
    }

    /// A default name ("Image", "Pasted Text") skips the names already in the folder: pasting the same image or
    /// text again adds "… 2" instead of asking to replace.
    @Test func clipboardPasteDefaultNamesSkipFolderNames() async throws {
        let pasteboard = beginPasteboard()
        defer { endPasteboard(pasteboard) }
        let state = try await openForClipboard()
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3])
        for _ in 0..<2 {
            pasteboard.setItems([["public.jpeg": jpeg]], options: [:])
            #expect(await state.paste(into: "src") == .add(into: "src"))
            #expect(state.pendingReplacement == nil)
            #expect(state.alert == nil)
        }
        #expect(state.model?.item(at: "src/Image.jpeg") != nil)
        #expect(state.model?.item(at: "src/Image 2.jpeg") != nil)

        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).txt")
        try Data("pasted".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        for _ in 0..<2 {
            pasteboard.setItemProviders([Self.unnamedFileProvider(file, type: "public.plain-text")],
                                        localOnly: true, expirationDate: nil)
            #expect(await state.paste(into: "src") == .add(into: "src"))
            #expect(state.pendingReplacement == nil)
            #expect(state.alert == nil)
        }
        #expect(state.model?.item(at: "src/Pasted Text.txt") != nil)
        #expect(state.model?.item(at: "src/Pasted Text 2.txt") != nil)
        await state.document.closeOnMain()
    }

    /// A copied package (.rtfd, .bundle) keeps its own type on the pasteboard; a plain folder is `public.folder`.
    /// Either pastes as a file. Its own type is the folder's content type: iOS 27 names a .bundle
    /// `com.apple.generic-bundle`, a `com.apple.bundle`.
    @Test func clipboardCopyProviderKeepsPackageType() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let pasteboard = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: pasteboard.name) }
        for (name, type) in [("Notes.rtfd", "com.apple.rtfd"), ("Plugin.bundle", "com.apple.bundle"),
                             ("Plain", UTType.folder.identifier)] {
            let folder = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: folder.appendingPathComponent("TXT.rtf"))
            let provider = ScreenState.copyProvider(folder)
            let own = try #require(provider.registeredTypeIdentifiers.first, "\(name)")
            #expect(provider.registeredTypeIdentifiers == [own], "\(name)")
            #expect(own == folder.contentTypeIdentifier, "\(name)")
            #expect(UTType(own)?.conforms(to: try #require(UTType(type))) == true, "\(name): \(own)")
            pasteboard.setItemProviders([provider], localOnly: true, expirationDate: nil)
            let pasted = try #require(pasteboard.itemProviders.first)
            #expect(DroppedItem.fileType(of: pasted) == own, "\(name)")
        }
    }

    /// The launch sweep is `exportRemoval`: no Copy starts until it ended (it could remove that Copy's folder).
    @Test func clipboardLaunchSweepGatesCopy() async throws {
        let pasteboard = beginPasteboard()
        defer { endPasteboard(pasteboard) }
        let state = try await openForClipboard()
        #expect(state.canCopy(["README.md"]))

        ScreenState.sweepClipboardExportsAtLaunch()
        #expect(ScreenState.exportRemoval != nil)
        #expect(!state.canCopy(["README.md"]))
        #expect(!(await state.copy(["README.md"])))
        await ScreenState.exportRemoval?.value
        #expect(ScreenState.exportRemoval == nil)
        #expect(await state.copy(["README.md"]))
        await ScreenState.exportRemoval?.value
        await state.document.closeOnMain()
    }

    /// Files from elsewhere (no Kernir item) paste as added files.
    @Test func clipboardPasteForeignFilesAdds() async throws {
        let pasteboard = beginPasteboard()
        defer { endPasteboard(pasteboard) }
        let state = try await openForClipboard()
        let file = try Fixture.copy("zip/deflate.zip")
        defer { try? FileManager.default.removeItem(at: file) }
        let provider = try #require(NSItemProvider(contentsOf: file))
        provider.suggestedName = file.lastPathComponent
        pasteboard.setItemProviders([provider], localOnly: true, expirationDate: nil)
        #expect(state.canPaste)

        #expect(await state.paste(into: "src") == .add(into: "src"))
        #expect(state.model?.item(at: "src/\(file.lastPathComponent)") != nil)
        #expect(state.alert == nil)
        await state.document.closeOnMain()
    }

    /// A save landing during Copy's export drops the copies, with the busy alert; a Text Encoding reopen
    /// (the model replaced) too. The pasteboard stays as it was.
    @Test func clipboardCopyDroppedBySaveOrReopen() async throws {
        let pasteboard = beginPasteboard()
        defer { endPasteboard(pasteboard) }
        let state = try await openForClipboard(extractDelay: .milliseconds(500))
        let other = try await openForClipboard(extractDelay: .milliseconds(500))

        let saved = Task { await state.copy(["README.md"]) }
        try await waitForClipboard { state.progress != nil }
        state.session.saveFraction = 0.5
        #expect(!(await saved.value))
        state.session.saveFraction = nil
        #expect(pasteboard.numberOfItems == 0)
        #expect(state.alert?.title == "Couldn't Copy")
        #expect(state.alert?.message == state.busyMessage(saving: true))
        // Its folder's removal (`exportRemoval`): no Copy starts until it is over.
        await ScreenState.exportRemoval?.value

        let reopened = Task { await other.copy(["README.md"]) }
        try await waitForClipboard { other.progress != nil }
        other.session.phase = .ready(ArchiveModel(reader: FakeReader(entries: SampleArchive().entries),
                                                  undoManager: nil))
        #expect(!(await reopened.value))
        #expect(pasteboard.numberOfItems == 0)
        #expect(other.alert?.title == "Couldn't Copy")
        #expect(other.alert?.message == other.busyMessage(saving: false))
        // Removed off the main actor, as `exportRemoval`.
        await ScreenState.exportRemoval?.value
        #expect(exportFolders().isEmpty)
        await state.document.closeOnMain()
        await other.document.closeOnMain()
    }

    /// Something else copied during Copy's export stays on the pasteboard: the copies are dropped, silently.
    @Test func clipboardCopyKeepsWhatWasCopiedMeanwhile() async throws {
        let pasteboard = beginPasteboard()
        defer { endPasteboard(pasteboard) }
        let state = try await openForClipboard(extractDelay: .milliseconds(500))

        let copied = Task { await state.copy(["README.md"]) }
        try await waitForClipboard { state.progress != nil }
        pasteboard.string = "theirs"
        #expect(!(await copied.value))
        #expect(pasteboard.string == "theirs")
        #expect(await clipboardItem(pasteboard) == nil)
        #expect(state.alert == nil)
        // Removed off the main actor, as `exportRemoval`.
        await ScreenState.exportRemoval?.value
        #expect(exportFolders().isEmpty)
        await state.document.closeOnMain()
    }

    /// A Copy whose window goes once its export is over, the progress sheet still up (`minimumSheetTime`),
    /// is dropped (`cancelRunningOperation`): its export folder goes at once (`perform`'s `onDropped`, off the
    /// main actor), not at the next Copy or launch sweep. Nothing goes on the pasteboard, and no alert. The
    /// window goes from `perform`'s `operationFinished`, at a known point: the export over, its result kept.
    @Test(.timeLimit(.minutes(1))) func clipboardCopyDroppedByTheWindowGoingRemovesItsExport() async throws {
        let pasteboard = beginPasteboard()
        defer { endPasteboard(pasteboard) }
        let state = try await openForClipboard()
        let parent = ArchiveClipboard.exportParent(in: FileManager.default.temporaryDirectory)

        // An earlier Copy's folder, or its removal still running, is no part of this one.
        await ScreenState.exportRemoval?.value
        let before = exportFolders()
        @MainActor final class Exported { var names: Set<String> = [] }
        let exported = Exported()
        state.operationFinished = { [weak state] in
            // The export is over: its new folder holds the copy.
            exported.names = self.exportFolders().subtracting(before).filter { name in
                FileManager.default.fileExists(atPath: parent.appendingPathComponent(name)
                    .appendingPathComponent("README.md").path)
            }
            state?.cancelRunningOperation()
        }
        #expect(!(await state.copy(["README.md"])))
        state.operationFinished = nil
        #expect(exported.names.count == 1, "the export never wrote its copy before it was dropped")
        // Removed off the main actor, as `exportRemoval`.
        await ScreenState.exportRemoval?.value
        #expect(exportFolders().isDisjoint(with: exported.names))
        #expect(pasteboard.numberOfItems == 0)
        #expect(state.alert == nil)
        await state.document.closeOnMain()
    }

    /// One Copy export at a time in the process: a second Copy, of another window too, is refused while one
    /// runs. The next Copy's export stays, the previous one's folder goes (off the main actor).
    @Test func clipboardCopyOneAtATimeAndPreviousExportRemoved() async throws {
        let pasteboard = beginPasteboard()
        defer { endPasteboard(pasteboard) }
        let state = try await openForClipboard(extractDelay: .milliseconds(300))
        let other = try await openForClipboard()

        let first = Task { await state.copy(["README.md"]) }
        try await waitForClipboard { state.progress != nil }
        #expect(!other.canCopy(["README.md"]))
        #expect(!(await other.copy(["README.md"])))
        #expect(await first.value)
        await ScreenState.exportRemoval?.value
        let before = exportFolders()
        #expect(before.count == 1)

        #expect(await other.copy(["brief.pdf"]))
        await ScreenState.exportRemoval?.value
        let after = exportFolders()
        #expect(after.count == 1)
        #expect(after.isDisjoint(with: before))
        #expect(pasteboard.itemProviders.compactMap(\.suggestedName) == ["brief.pdf"])
        await state.document.closeOnMain()
        await other.document.closeOnMain()
    }

    /// A cut moved after Replace leaves the pasteboard: undoing the move doesn't let it paste again. One
    /// another writer replaced meanwhile stays.
    @Test func clipboardCutClearedAfterReplace() async throws {
        let pasteboard = beginPasteboard()
        defer { endPasteboard(pasteboard) }
        let state = try await openForClipboard()
        #expect(await state.copy(["README.md"]))
        #expect(await state.paste(into: "src") == .add(into: "src"))

        state.cut(["README.md"])
        #expect(await state.paste(into: "src") == .move(["README.md"], into: "src"))
        #expect(state.pendingReplacement?.moving == ["README.md"])
        state.confirmReplacement()
        #expect(state.model?.item(at: "README.md") == nil)
        #expect(pasteboard.numberOfItems == 0)
        state.undo()
        #expect(state.model?.item(at: "README.md") != nil)
        #expect(!state.canPaste)
        #expect(await state.paste(into: "src") == nil)

        state.cut(["README.md"])
        #expect(await state.paste(into: "src") == .move(["README.md"], into: "src"))
        pasteboard.string = "another writer"
        state.confirmReplacement()
        #expect(state.model?.item(at: "README.md") == nil)
        #expect(pasteboard.string == "another writer")
        await state.document.closeOnMain()
    }
}

private extension URL {
    /// The file's content type, as `copyProvider` reads it.
    var contentTypeIdentifier: String? {
        (try? resourceValues(forKeys: [.contentTypeKey]))?.contentType?.identifier
    }
}

private extension ScreenState {
    /// A paste of what the test's pasteboard holds, as the system paste control hands it over.
    func paste(into folder: String) async -> PastePlan? {
        await paste(Self.pasteboard.itemProviders, into: folder)
    }
}
