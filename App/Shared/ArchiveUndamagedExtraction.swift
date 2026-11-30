import Foundation
import KernirCore

/// "Extract Undamaged Items…" on Test Archive's result (the Mac result sheet, the iOS result list): whether it
/// shows, enabled or disabled with a note, and the paths it extracts. Pure: no UI, no I/O.
enum ArchiveUndamagedExtraction: Equatable {
    /// Nothing is damaged (items only needing a password aren't), or nothing is left undamaged: no button.
    case unavailable
    /// The document has unsaved edits: Extract writes the window's items, edits included, not the tested
    /// file's. The button shows disabled, with `note`.
    case needsSave
    /// A retest with a password the user entered read with a reader of its own: Extract reads with the
    /// window's, opened with another password or none. The button shows disabled, with `note`.
    case readWithEnteredPassword
    /// What Extract gets: `ArchiveTestSummary.undamagedExtractionPaths`, never empty.
    case paths(Set<String>)

    /// - Parameters:
    ///   - testedEntries: the full listing of the archive file the test read (its reader's `entries`), never
    ///     the window's edited one.
    ///   - hasUnsavedChanges: the document has edits the tested file doesn't have.
    ///   - testedWindowsReader: the test read with the window's own reader, not one opened with a password the
    ///     user entered (Enter Password…).
    init(_ summary: ArchiveTestSummary, testedEntries: [ArchiveEntry], hasUnsavedChanges: Bool,
         testedWindowsReader: Bool) {
        guard summary.damagedLine != nil else {
            self = .unavailable
            return
        }
        let paths = Set(summary.undamagedExtractionPaths(allEntries: testedEntries))
        if paths.isEmpty {
            self = .unavailable
        } else if !testedWindowsReader {
            // Saving wouldn't help here.
            self = .readWithEnteredPassword
        } else {
            self = hasUnsavedChanges ? .needsSave : .paths(paths)
        }
    }

    var showsButton: Bool { self != .unavailable }
    var isEnabled: Bool { if case .paths = self { true } else { false } }
    /// Under the button when it is disabled.
    var note: String? {
        switch self {
        case .needsSave:
            Self.needsSaveNote
        case .readWithEnteredPassword:
            String(localized: "Items read with the password you entered can’t be extracted from this window.",
                   table: "Shared",
                   comment: "Test Archive result sheet: under the disabled Extract Undamaged Items… button after the archive was tested again with a password typed in Enter Password…. The window reads the archive with the password it was opened with (or none).")
        case .unavailable, .paths:
            nil
        }
    }

    /// `needsSave`'s note; iOS also says it when the archive changed while the folder picker or a conflict
    /// question was up.
    static var needsSaveNote: String {
        String(localized: "Save or revert the archive, then test it again to extract its undamaged items.",
               table: "Shared",
               comment: "Test Archive result sheet: under the disabled Extract Undamaged Items… button when the archive has unsaved changes. The test read the archive file on disk.")
    }
}

/// The window's model as a Test Archive began reading with its reader: its snapshot and edits then.
@MainActor
struct TestedArchiveModel {
    private weak var model: ArchiveModel?
    private let snapshotGeneration: Int
    private let changes: ArchiveChangeSet

    init(_ model: ArchiveModel) {
        self.model = model
        snapshotGeneration = model.snapshotGeneration
        changes = model.changes
    }

    /// `current` is that model, with no save adopted and no edit since.
    func isCurrent(_ current: ArchiveModel?) -> Bool {
        guard let model, let current, model === current else { return false }
        return current.snapshotGeneration == snapshotGeneration && current.changes == changes
    }
}

extension ArchiveModel {
    /// Of `paths` (`ArchiveTestSummary.undamagedExtractionPaths`), those this model lists as a file or an empty
    /// folder, as it spells them, each once (an NFC and an NFD spelling reach one item): Extract takes a folder
    /// with everything below it, which could include a damaged item.
    func undamagedPathsToExtract(_ paths: Set<String>) -> Set<String> {
        Set(paths.compactMap { item(at: $0) }.filter { $0.children?.isEmpty ?? true }.map(\.path))
    }
}
