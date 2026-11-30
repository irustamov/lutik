import Foundation
import KernirCore

/// What a tap on a row does (`ScreenState.opening(for:)`).
enum EntryOpening: Equatable {
    /// A folder: its level is pushed (`openFolder`).
    case folder
    /// An archive inside the archive (#6): opens as an archive of its own (`openNested`).
    case nestedArchive
    /// Any other file: Quick Look (`preview`).
    case preview
}

/// Nested archives (#6, iOS): an archive entry opens from a copy of its own, full screen over the
/// parent, as an untitled copy: Save is Save As Copy, edits never reach the parent, and Done asks
/// about unsaved edits. The view controller presents it (`openNestedArchive`) and owns the copy.
extension ScreenState {
    /// This document is a nested archive's copy (`ArchiveDocument.isNestedCopy`).
    var isNestedCopy: Bool { document.isNestedCopy }

    /// Edits no save holds: `hasChanges`, except that a nested archive's copy counts as saved for the
    /// edits its last saved copy holds (`savedCopyChanges`). Save and Done's question go by this.
    var hasUnsavedEdits: Bool {
        guard hasChanges else { return false }
        guard isNestedCopy, let saved = savedCopyChanges else { return true }
        return model?.changes != saved
    }

    /// "Open in New Window" on a nested archive's row (#6 S4): only where there is a new window to
    /// open it in (`openNestedArchiveInNewWindow`: iPad, multiple windows).
    var offersOpenInNewWindow: Bool { openNestedArchiveInNewWindow != nil }

    /// "Remember in Keychain" on the password sheet: never for a nested archive's temporary copy.
    var offersRememberPassword: Bool { !isNestedCopy }

    /// A folder, a nested archive (by name only: `NestedArchive.isArchiveEntry`) or a file to preview.
    func opening(for item: ArchiveItem) -> EntryOpening {
        if item.isDirectory { return .folder }
        return NestedArchive.isArchiveEntry(name: item.name) ? .nestedArchive : .preview
    }

    /// A tap on the row at `path`: its folder opens, a nested archive opens, or the file previews.
    func open(_ path: String) async {
        guard let item = model?.item(at: path) else { return }
        switch opening(for: item) {
        case .folder: openFolder?(item.path)
        case .nestedArchive: await openNested(item.path)
        case .preview: await preview(item.path)
        }
    }

    /// Opens the archive entry at `path` as a nested archive: extracted, then copied into a folder of
    /// its own (`NestedArchiveCopy`, in `nestedCopyDirectory`) under the delayed progress sheet, whose
    /// Cancel leaves no copy; then handed to `openNestedArchive` once the sheet has gone. The copy is
    /// independent of this document's reader, so a save or reopen meanwhile doesn't drop it. A failure
    /// (disk full included) shows the usual alert. `inNewWindow` ("Open in New Window", #6 S4): the copy
    /// goes to `openNestedArchiveInNewWindow` instead.
    func openNested(_ path: String, inNewWindow: Bool = false) async {
        guard allowsPresenting, let model, let item = model.item(at: path), !item.isDirectory else { return }
        let directory = nestedCopyDirectory
        let name = item.name
        do {
            let copy = try await perform(String(localized: "Opening “\(name)”…",
                                                comment: "Progress sheet title while an archive inside the open archive is extracted to open it. %@ = the inner archive's file name."),
                                         showingAfter: preparingSheetDelay,
                                         onDropped: { NestedArchiveCopy.remove($0) }) { _ in
                let extracted = try await model.localFileURL(for: path, purpose: .preview)
                return try await NestedArchiveCopy.make(from: extracted, name: name, in: directory)
            }
            presentNestedArchive(copy, newWindow: inNewWindow)
        } catch {
            report(error, title: String(localized: "Couldn't open “\(name)”",
                                        comment: "Alert title when an archive inside the open archive can't be opened. %@ = the inner archive's file name."))
        }
    }

    // MARK: - Done

    /// Done on a nested archive: closes it when no edits are unsaved (`closeDocument`), else asks with
    /// the alert "Save…" / "Don't Save" / "Cancel" (`isDoneAlertShown`).
    func requestDone() {
        if hasUnsavedEdits {
            isDoneAlertShown = true
        } else {
            closeDocument?()
        }
    }

    /// "Save…": Save As Copy; once the copy is moved into place the nested archive closes
    /// (`copyMoveDidFinish`). Cancelling the options sheet or the file mover keeps it open.
    func doneAlertSave() {
        isDoneAlertShown = false
        closesAfterCopySave = true
        beginSaveAsCopy()
        if saveAsCopyRequest == nil { dropCloseAfterCopySave() }
    }

    /// "Save…" in Done's alert won't close the nested archive after all (its options sheet or file
    /// mover cancelled, the copy failed): `doneDidCancel`. Nothing for a Save As Copy of its own.
    func dropCloseAfterCopySave() {
        guard closesAfterCopySave else { return }
        closesAfterCopySave = false
        doneDidCancel?()
    }

    /// "Don't Save": the edits are dropped (`ArchiveDocument.discardChanges`), so closing writes nothing.
    func doneAlertDiscard() {
        isDoneAlertShown = false
        document.discardChanges()
        closeDocument?()
    }

    /// "Cancel": the nested archive stays open with its edits.
    func doneAlertCancel() {
        isDoneAlertShown = false
        doneDidCancel?()
    }
}
