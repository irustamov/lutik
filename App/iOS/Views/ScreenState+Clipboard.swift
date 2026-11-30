import Foundation
import UIKit
import UniformTypeIdentifiers
import KernirCore

// Copy, Cut and Paste of archive items on iOS. The rules are `ArchivePaste`'s
// (App/Shared/ArchiveClipboard.swift); this part reads and writes the pasteboard.
//
// - Copy extracts the items into a fresh `Kernir-Clipboard-<process>/<UUID>` folder under the progress sheet
//   ("Copying…", Cancel) and puts one file provider per copy on the pasteboard, the first also carrying the
//   Kernir item (`.ownProcess`). The previous Copy's folder goes then: a paste here stages its own copy
//   (`addDropped`), so nothing reads it later, and it is removed off the main actor (`exportRemoval`). One Copy
//   export at a time, in the whole process.
// - Cut puts the Kernir item only: a paste in this document moves the items, anywhere else it is refused.
// - Paste adds the pasteboard's files (`addDropped`: Replace via `PendingReplacement`), moves a cut of this
//   document (`move(_:into:)`), or says why not in one alert.

extension ScreenState {
    /// The pasteboard Copy, Cut and Paste use: the general one; tests set a uniquely named one.
    @MainActor static var pasteboard: UIPasteboard = .general

    /// A Copy export, or a paste loading the pasteboard's files, runs somewhere in the process: no other
    /// starts. `removeExports` after a Copy would delete a running export's folder, or the copies a paste
    /// still reads, of this or another document's window.
    @MainActor private(set) static var clipboardOperations = 0 {
        didSet { ClipboardChanges.shared.bump() }
    }

    /// The previous Copy's export folders going, off the main actor, after a Copy (or a dropped or refused
    /// Copy's own folder): no Copy starts until they are gone (the sweep would take the new export's folder
    /// too). A paste may: it reads the kept one. Each removal runs after the one before it, so a sweep never
    /// races another removal for the same folder. Tests await it.
    @MainActor private(set) static var exportRemoval: Task<Void, Never>? {
        didSet { ClipboardChanges.shared.bump() }
    }
    /// The removals started as `exportRemoval`: only the latest one, once over, clears it.
    @MainActor private static var exportRemovals = 0

    /// The pasteboard's change count right after Lutik last wrote it, by pasteboard name: a cut pasted
    /// once is cleared only while it is still ours.
    @MainActor private static var clipboardWrites: [String: Int] = [:]

    // MARK: - Availability

    /// `paths` can be copied: it extracts, so read-only archives too; not while presenting is off, while a
    /// save or a Text Encoding reopen runs (the copies would be dropped at the end), while an operation of
    /// this document runs (the progress sheet), or while a Copy export, its folders' removal or a paste
    /// runs anywhere.
    func canCopy(_ paths: [String]) -> Bool {
        _ = ClipboardChanges.shared.tick
        guard allowsPresenting, !isBusy, runningOperations == 0, Self.clipboardOperations == 0,
              Self.exportRemoval == nil, let model, !paths.isEmpty else { return false }
        return paths.allSatisfy { model.item(at: $0) != nil }
    }

    /// `paths` can be cut: names can change (`canAdd`).
    func canCut(_ paths: [String]) -> Bool {
        guard canAdd, let model, !paths.isEmpty else { return false }
        return paths.allSatisfy { model.item(at: $0) != nil }
    }

    /// Something may be pasted: files can be added and the pasteboard holds the Lutik item or a file
    /// (`DroppedItem.fileType`). Its types only, never its contents: no paste prompt while menus validate.
    /// Observed through `ClipboardChanges`: the pasteboard and the process-wide gates aren't.
    var canPaste: Bool {
        _ = ClipboardChanges.shared.tick
        guard canAdd, runningOperations == 0, Self.clipboardOperations == 0 else { return false }
        return Self.holdsPasteable(Self.pasteboard)
    }

    /// `pasteboard` holds the Lutik item or a file (`pastedFileType`), by its items' types (metadata: no
    /// paste prompt).
    static func holdsPasteable(_ pasteboard: UIPasteboard) -> Bool {
        guard pasteboard.numberOfItems > 0, let items = pasteboard.types(forItemSet: nil) else { return false }
        return items.contains { types in
            types.contains(ArchiveClipboard.typeIdentifier) || pastedFileType(in: types) != nil
        }
    }

    /// The type a pasteboard item with `types` pastes as a file of (`DroppedItem.fileType`); nil when it is no
    /// file, or only the Lutik item. Paste's gate and Paste both ask it. An item's name isn't metadata: a text
    /// type counts as a file unless the item is `named` or also carries the UTF-8 or UTF-16 plain text a text
    /// snippet (`UIPasteboard.string`) writes; a text file copied in Files lists its own type only.
    static func pastedFileType(in types: [String], named: Bool = false) -> String? {
        let snippet = types.contains(UTType.utf8PlainText.identifier)
            || types.contains(UTType.utf16PlainText.identifier)
        let type = DroppedItem.fileType(in: types, named: named || !snippet)
        return type == ArchiveClipboard.typeIdentifier ? nil : type
    }

    /// The name an unnamed text file pastes under: "Pasted Text" with `type`'s extension.
    static func pastedTextName(_ type: String) -> String {
        let base = String(localized: "ScreenState.pastedTextName", defaultValue: "Pasted Text",
                          comment: "File name for a text file pasted (Paste) from the clipboard that has no name of its own. It becomes the file's name inside the archive, followed by the extension (e.g. “Pasted Text.txt”). Avoid “/” and “:”.")
        guard let ext = UTType(type)?.preferredFilenameExtension else { return base }
        return "\(base).\(ext)"
    }

    /// The name unnamed image data (copied in Photos or Safari) pastes or drops under: "Image" with `type`'s
    /// extension. Nonisolated: a drop's items name their data off main (`DroppedItems`).
    nonisolated static func pastedImageName(_ type: String) -> String {
        let base = String(localized: "ScreenState.pastedImageName", defaultValue: "Image",
                          comment: "File name for an image pasted (Paste) from the clipboard that has no name of its own (copied in Photos or Safari). It becomes the file's name inside the archive, followed by the extension (e.g. “Image.jpeg”). Avoid “/” and “:”.")
        guard let ext = UTType(type)?.preferredFilenameExtension else { return base }
        return "\(base).\(ext)"
    }

    /// The name any other unnamed data (a PDF from another app) pastes under: "Pasted Item" with `type`'s
    /// extension, none when the type has none.
    static func pastedItemName(_ type: String) -> String {
        let base = String(localized: "ScreenState.pastedItemName", defaultValue: "Pasted Item",
                          comment: "File name for a file pasted (Paste) from the clipboard that has no name of its own and is neither an image nor text (e.g. a PDF from another app). It becomes the file's name inside the archive, followed by the extension (e.g. “Pasted Item.pdf”). Avoid “/” and “:”.")
        guard let ext = UTType(type)?.preferredFilenameExtension else { return base }
        return "\(base).\(ext)"
    }

    /// Whether an unnamed provider of `type` (not text, not an image) pastes as "Pasted Item": data with no
    /// name to recover. Not a folder (it keeps its received name), not a provider that carries a file URL (its
    /// name is recoverable), not a file of the Lutik Copy being pasted (`isCopyFile`: it keeps its exported name).
    static func namesAsPastedItem(_ provider: NSItemProvider, type: String, isCopyFile: Bool) -> Bool {
        guard !isCopyFile else { return false }
        if UTType(type)?.conforms(to: .directory) == true { return false }
        return !provider.registeredTypeIdentifiers.contains(UTType.fileURL.identifier)
    }

    // MARK: - Copy, Cut, Paste

    /// Copy: extracts `paths` under the progress sheet ("Copying…", Cancel), then puts the copies and the
    /// Lutik item on the pasteboard. A cancel is silent; a failure gets one alert and leaves the pasteboard
    /// as it was. When something else was copied meanwhile (the change count moved), the copies are dropped,
    /// silently. When a save or a Text Encoding reopen landed meanwhile (the model swapped, its snapshot
    /// adopted, a save still writing), the copies are dropped instead, with the busy alert. True once the
    /// pasteboard was written.
    @discardableResult
    func copy(_ paths: [String]) async -> Bool {
        guard canCopy(paths), let model else { return false }
        let clipboard = ArchiveClipboard(source: dragSourceID, operation: .copy, paths: paths)
        guard !clipboard.paths.isEmpty else { return false }
        // The save and reopen counters (as `share`): a save that ends meanwhile adopts a new snapshot
        // (`snapshotGeneration`), one still writing shows as `isSaving`, a reopen counts in the document.
        let generation = model.snapshotGeneration
        let reopens = document.nameEncodingReopens
        // Something else copied meanwhile stays on the pasteboard.
        let pasteboard = Self.pasteboard
        let changeCount = pasteboard.changeCount
        Self.clipboardOperations += 1
        defer { Self.clipboardOperations -= 1 }
        let exported: (folder: URL, urls: [URL])
        do {
            // The window gone once the export is over: its folder goes now, not at the next Copy or launch sweep.
            exported = try await perform(ArchiveClipboard.progressTitle,
                                         onDropped: { Self.removeExportInBackground($0.folder) }) { progress in
                try await ArchiveClipboard.export(clipboard.paths, from: model, progress: progress)
            }
        } catch {
            if error is CancellationError || (error as? ArchiveError) == .cancelled { return false }
            report(error, title: copyFailureTitle)
            return false
        }
        let reopened = self.model !== model || document.nameEncodingReopens != reopens
        let saved = isSaving || model.snapshotGeneration != generation
        let replaced = pasteboard.changeCount != changeCount
        guard !Task.isCancelled, !reopened, !saved, !replaced, !exported.urls.isEmpty else {
            // Never on the pasteboard: only this export's folder goes. Silent when something else was copied.
            Self.removeExportInBackground(exported.folder)
            if !Task.isCancelled, !replaced, reopened || saved {
                alert = AlertContent(title: copyFailureTitle, message: busyMessage(saving: saved && !reopened))
            }
            return false
        }
        // The Lutik item as an item of its own: the system paste control (PasteButton) hands over one type
        // per item, so on a file's item it would come as the file or as itself, never both.
        // It carries the names the copies were exported under, which Paste names them from.
        var item = clipboard
        item.names = exported.urls.map(\.lastPathComponent)
        let carrier = NSItemProvider()
        Self.registerItem(item.encoded(), on: carrier)
        write(exported.urls.map(Self.copyProvider) + [carrier])
        // The previous Copy's folder: only after this export returned (one at a time, `clipboardOperations`),
        // off the main actor (a multi-GB tree), and no Copy starts until it is gone (`exportRemoval`).
        Self.removeExports(keeping: exported.folder)
        return true
    }

    /// One copy on the pasteboard, named as the item. A folder is a file of its own type when that is a folder type
    /// (a package: .rtfd, .bundle), else `public.folder`: `NSItemProvider(contentsOf:)` gives a folder no file type,
    /// and the pasteboard can't save it (Paste then finds nothing). Nonisolated: UIKit calls the handler off main.
    nonisolated static func copyProvider(_ url: URL) -> NSItemProvider {
        let provider: NSItemProvider
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .contentTypeKey])
        if values?.isDirectory == true {
            let type = values?.contentType.flatMap { $0.conforms(to: .directory) ? $0 : nil } ?? .folder
            provider = NSItemProvider()
            provider.registerFileRepresentation(forTypeIdentifier: type.identifier, fileOptions: [],
                                                visibility: .all) { completion in
                completion(url, false, nil)
                return nil
            }
        } else {
            provider = NSItemProvider(contentsOf: url) ?? NSItemProvider()
        }
        provider.suggestedName = url.lastPathComponent
        return provider
    }

    /// Removes Copy's export folders but `kept`'s off the main actor, as `exportRemoval`: no Copy starts until
    /// they are gone. After a Copy (`kept`: its folder) and at launch (`sweepClipboardExportsAtLaunch`).
    private static func removeExports(keeping kept: URL?) {
        removeAsExportRemoval {
            ArchiveClipboard.removeExports(in: FileManager.default.temporaryDirectory, keeping: kept)
        }
    }

    /// Removes one Copy's export folder, never put on the pasteboard, off the main actor (a multi-GB tree), as
    /// `exportRemoval`: no Copy or paste reads that folder, but the next Copy's sweep (`removeExports`) waits
    /// for it, so the two never remove the same folder at once.
    private static func removeExportInBackground(_ folder: URL) {
        removeAsExportRemoval { ArchiveClipboard.removeExport(folder) }
    }

    /// Runs `remove` off the main actor as `exportRemoval`, once the removal before it is over.
    private static func removeAsExportRemoval(_ remove: @escaping @Sendable () -> Void) {
        let previous = exportRemoval
        let removal = Task.detached(priority: .utility) {
            await previous?.value
            remove()
        }
        exportRemovals += 1
        let started = exportRemovals
        exportRemoval = Task { @MainActor in
            await removal.value
            if exportRemovals == started { exportRemoval = nil }
        }
    }

    private var copyFailureTitle: String {
        String(localized: "Couldn't Copy",
               comment: "Alert title when copying archive items to the clipboard (Copy) fails; the reason is shown below it.")
    }

    /// Cut: puts the Lutik item (no files) on the pasteboard; a paste in this document moves the items.
    func cut(_ paths: [String]) {
        guard canCut(paths) else { return }
        let clipboard = ArchiveClipboard(source: dragSourceID, operation: .cut, paths: paths)
        guard !clipboard.paths.isEmpty else { return }
        let provider = NSItemProvider()
        Self.registerItem(clipboard.encoded(), on: provider)
        write([provider])
    }

    /// Paste of `providers`, the pasteboard's items the system paste control or command handed over: ＋'s
    /// Paste button (`PasteButton`), the empty-space menu's Paste (`ArchiveEmptySpaceMenu`) and ⌘V
    /// (`ArchiveNavigationController`) all start it, into the folder on screen. Never a pasteboard read of
    /// its own: that brings the system's paste prompt, and a refusal fails every load. Tests await the task.
    @discardableResult
    func startPaste(_ providers: [NSItemProvider], into folder: String) -> Task<PastePlan?, Never> {
        Task { await paste(providers, into: folder) }
    }

    /// The types ＋'s system paste control (`PasteButton`) takes: the Lutik item, any file, any folder. It
    /// hands over one provider per pasteboard item, with the first of these the item conforms to, no name.
    static var pasteContentTypes: [UTType] {
        [UTType(exportedAs: ArchiveClipboard.typeIdentifier), .data, .directory]
    }

    /// Paste of `providers` (`startPaste`) into `folder` (the folder on screen): files add with Replace / Stop,
    /// a cut of this document moves (one "Move" undo step) and is cleared from the pasteboard once the items
    /// moved, after the Replace question too (`clearPastedCut`), while the pasteboard is still ours: an undone
    /// move is never pasted again. A refusal gets one alert, as nothing to paste does (the gate saw one, Paste
    /// found none). A text file without a name pastes as "Pasted Text" (`pastedTextName`). The plan it followed,
    /// nil when nothing was pasted.
    @discardableResult
    func paste(_ providers: [NSItemProvider], into folder: String) async -> PastePlan? {
        guard canPaste, model != nil else { return nil }
        // Metadata only, no paste prompt: a pasted cut is cleared while the pasteboard is still this one.
        let pasteboard = Self.pasteboard
        let name = pasteboard.name.rawValue
        let changeCount = pasteboard.changeCount
        Self.clipboardOperations += 1
        defer { Self.clipboardOperations -= 1 }
        var clipboard: ArchiveClipboard?
        // The Copy's own file providers: their real names stay, whatever the counts say.
        var copyProviders = Set<ObjectIdentifier>()
        if let carrier = providers.first(where: { $0.registeredTypeIdentifiers.contains(ArchiveClipboard.typeIdentifier) }) {
            let data = await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
                Self.loadItem(from: carrier) { continuation.resume(returning: $0) }
            }
            clipboard = data.flatMap(ArchiveClipboard.decoded)
        }
        // The system paste control (PasteButton) hands over no names: a Copy's files are named, in order, as the
        // Copy exported them (the Lutik item's `names`, already told apart: "x.txt", "x 2.txt"), when one comes
        // for each. Without names (an item of an older Lutik), from the paths' last components.
        if let clipboard, clipboard.operation == .copy {
            let copies = providers.filter { !$0.registeredTypeIdentifiers.contains(ArchiveClipboard.typeIdentifier) }
            copyProviders = Set(copies.map(ObjectIdentifier.init))
            var names = clipboard.names
            if names.isEmpty {
                var seen = Set<String>()
                names = clipboard.paths.map { StagingArea.uniqueName(($0 as NSString).lastPathComponent, among: &seen) }
            }
            if copies.count == names.count {
                for (provider, name) in zip(copies, names) where (provider.suggestedName ?? "").isEmpty {
                    provider.suggestedName = name
                }
            }
        }
        // The gate's rule (`pastedFileType`): the item's own type is no file, a cut's provider holds nothing to
        // add. An unnamed text file gets a name, or `addDropped` would skip it as a text snippet.
        var files: [NSItemProvider] = []
        // The providers named "Pasted Item": that name is final, the temporary file's extension adds nothing.
        var exactNames = Set<ObjectIdentifier>()
        // A default name skips the folder's names too: pasting the same image again adds "Image 2", no Replace.
        var defaultNames = Set((model?.children(of: folder) ?? []).map { $0.name.lowercased() })
        for provider in providers {
            guard let type = Self.pastedFileType(in: provider.registeredTypeIdentifiers,
                                                 named: !(provider.suggestedName ?? "").isEmpty) else { continue }
            if DroppedItem.fileType(of: provider) == nil {
                provider.suggestedName = StagingArea.uniqueName(Self.pastedTextName(type), among: &defaultNames)
            } else if (provider.suggestedName ?? "").isEmpty, UTType(type)?.conforms(to: .image) == true,
                      !copyProviders.contains(ObjectIdentifier(provider)) {
                // Image data (Photos, Safari): the pasteboard's file is named by a hash. A Lutik Copy's own
                // files keep their exported names, even when the count does not match.
                provider.suggestedName = StagingArea.uniqueName(Self.pastedImageName(type), among: &defaultNames)
            } else if (provider.suggestedName ?? "").isEmpty,
                      Self.namesAsPastedItem(provider, type: type, isCopyFile: copyProviders.contains(ObjectIdentifier(provider))) {
                // Any other data (a PDF): the system would name it from a temporary file.
                provider.suggestedName = StagingArea.uniqueName(Self.pastedItemName(type), among: &defaultNames)
                exactNames.insert(ObjectIdentifier(provider))
            }
            files.append(provider)
        }
        guard let model, canAdd else { return nil }
        guard let plan = ArchivePaste.plan(clipboard, hasFiles: !files.isEmpty, here: dragSourceID, into: folder,
                                           exists: { model.item(at: $0) != nil })
        else {
            alert = AlertContent(title: ArchivePaste.refusalTitle, message: Self.nothingToPasteMessage)
            return nil
        }
        switch plan {
        case .add(let directory):
            await addDropped(files, to: directory, exactNames: exactNames)
        case .move(let roots, let directory):
            // All already there: nothing to do, and the cut stays.
            guard !roots.isEmpty else { break }
            move(roots, into: directory)
            if pendingReplacement?.moving == roots {
                // Cleared once Replace moved them (`confirmReplacement`), if the pasteboard is unchanged.
                pendingReplacement?.pastedCut = PastedCut(pasteboard: name, changeCount: changeCount)
            } else if !roots.contains(where: { model.item(at: $0) != nil }) {
                Self.clearIfStillOurs(pasteboard)
            }
        case .refuse(let refusal):
            alert = AlertContent(title: ArchivePaste.refusalTitle, message: ArchivePaste.message(for: refusal))
        }
        return plan
    }

    /// Paste's alert message (title `ArchivePaste.refusalTitle`) when its plan comes out empty.
    static var nothingToPasteMessage: String {
        String(localized: "Nothing on the clipboard can be pasted here.",
               comment: "Alert message under “Couldn't Paste” when the clipboard looked like it held files or copied archive items, but none could be pasted.")
    }

    // MARK: - The pasteboard

    /// Replaces the pasteboard's items with `providers` and notes the change count as ours.
    private func write(_ providers: [NSItemProvider]) {
        let pasteboard = Self.pasteboard
        pasteboard.setItemProviders(providers, localOnly: false, expirationDate: nil)
        Self.clipboardWrites[pasteboard.name.rawValue] = pasteboard.changeCount
    }

    /// After Replace moved a pasted cut's items (`confirmReplacement`): the cut leaves the pasteboard, when
    /// the items did move and the pasteboard still holds that cut, ours.
    func clearPastedCut(_ cut: PastedCut, moved paths: [String]) {
        let pasteboard = Self.pasteboard
        guard let model, !paths.contains(where: { model.item(at: $0) != nil }),
              pasteboard.name.rawValue == cut.pasteboard, pasteboard.changeCount == cut.changeCount else { return }
        Self.clearIfStillOurs(pasteboard)
    }

    /// Clears `pasteboard` when Lutik's last write is still what it holds.
    static func clearIfStillOurs(_ pasteboard: UIPasteboard) {
        let name = pasteboard.name.rawValue
        guard let written = clipboardWrites[name], written == pasteboard.changeCount else { return }
        pasteboard.items = []
        clipboardWrites[name] = nil
    }

    /// The Lutik item on `provider`, for this process only. Nonisolated: UIKit calls the handler off main.
    private nonisolated static func registerItem(_ data: Data, on provider: NSItemProvider) {
        provider.registerDataRepresentation(forTypeIdentifier: ArchiveClipboard.typeIdentifier,
                                            visibility: .ownProcess) { completion in
            completion(data, nil)
            return nil
        }
    }

    /// Loads the Lutik item's data from `provider`; nil when it has none. Nonisolated, so the handler UIKit
    /// calls off main isn't a main-actor closure.
    private nonisolated static func loadItem(from provider: NSItemProvider,
                                             _ done: @escaping @Sendable (Data?) -> Void) {
        _ = provider.loadDataRepresentation(forTypeIdentifier: ArchiveClipboard.typeIdentifier) { data, _ in
            done(data)
        }
    }

    /// The launch sweep (`AppDelegate`): `sweepClipboardExports` off the main actor, as `exportRemoval`, so
    /// a Copy started right at launch doesn't run while it may still remove that Copy's folder.
    static func sweepClipboardExportsAtLaunch() {
        removeExports(keeping: nil)
    }

    /// The launch sweep of Copy's export folders (`AppDelegate`): those of runs that are gone. Never one
    /// another running process holds (`ArchiveClipboard.removeExports`).
    nonisolated static func sweepClipboardExports(in temporary: URL = FileManager.default.temporaryDirectory) {
        ArchiveClipboard.removeExports(in: temporary, keeping: nil)
    }
}

/// A cut pasted into a folder holding items of the same names: its pasteboard and change count, so Replace
/// clears that cut once the items moved (`ScreenState.clearPastedCut`).
struct PastedCut {
    var pasteboard: String
    var changeCount: Int
}

/// Bumped when what Copy's and Paste's gates read may have changed unobserved: the pasteboard (a change in
/// this app, or in another one while Lutik was away: back in the foreground, active again), and the
/// process-wide clipboard gates (a Copy or a paste in another window). `canCopy` and `canPaste` read `tick`,
/// so SwiftUI updates the row menu's Copy and the ＋ menu's Paste. Notifications only: no pasteboard read.
@MainActor @Observable
final class ClipboardChanges {
    static let shared = ClipboardChanges()

    private(set) var tick = 0
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    private init() {
        let names: [Notification.Name] = [
            UIPasteboard.changedNotification, UIPasteboard.removedNotification,
            UIApplication.willEnterForegroundNotification, UIApplication.didBecomeActiveNotification,
            UIScene.willEnterForegroundNotification, UIScene.didActivateNotification,
        ]
        observers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { ClipboardChanges.shared.bump() }
            }
        }
    }

    func bump() {
        tick &+= 1
    }
}
