import Foundation
import KernirCore

/// What File > Test Archive shows once the engine's test ends (`ArchiveActions.testArchive`). Pure: no UI, no I/O.
enum ArchiveTestOutcome {
    /// Cancel, or the window closing: nothing shows.
    case cancelled
    /// The test couldn't read any entry without a (right) password: ask for one, then test again.
    /// `wrongPassword`: the archive's password is wrong ("Wrong password. Try again."), not missing.
    case needsPassword(wrongPassword: Bool)
    /// The test couldn't read anything (I/O, unsupported format, ...): the error alert.
    case failed(any Error)
    /// Every entry read without errors: an alert with the title and `cleanAlertText`.
    case clean(ArchiveTestSummary, note: String?)
    /// Damage, items needing a password, or items never reached: the result sheet. `offersPassword`: some
    /// entries need a password the test didn't have, or one other than it had ("Enter Password…").
    case problems(ArchiveTestSummary, note: String?, offersPassword: Bool)

    /// - Parameters:
    ///   - result: what `ArchiveReading.test(progress:)` returned or threw.
    ///   - isCancelled: the test's task was cancelled; a reader that ignored it still shows nothing.
    ///   - hasUnsavedChanges: the document has edits the tested file on disk doesn't have.
    ///   - refusedSave: a save's test of the original refused to replace it (`ArchiveDocument.testBeforeReplacing`):
    ///     the note says nothing was saved, in place of the unsaved-changes note: with unsaved changes it names
    ///     Save As… (`TestBeforeReplaceSettings.notSavedUseSaveAsNote`), else only `notSavedLine`.
    init(result: Result<ArchiveTestReport, any Error>, isCancelled: Bool, archiveName: String,
         format: ArchiveFormat, hasUnsavedChanges: Bool, refusedSave: Bool = false,
         appName: String = AppDisplayName.current) {
        if isCancelled {
            self = .cancelled
            return
        }
        switch result {
        case .failure(let error):
            if ArchiveActions.isCancellation(error) {
                self = .cancelled
            } else if case ArchiveError.passwordRequired = error {
                self = .needsPassword(wrongPassword: false)
            } else if case ArchiveError.wrongPassword = error {
                self = .needsPassword(wrongPassword: true)
            } else {
                self = .failed(error)
            }
        case .success(let report):
            let summary = ArchiveTestSummary(report: report, archiveName: archiveName, format: format,
                                             appName: appName)
            let note = refusedSave
                ? (hasUnsavedChanges ? TestBeforeReplaceSettings.notSavedUseSaveAsNote
                                     : TestBeforeReplaceSettings.notSavedLine)
                : Self.unsavedChangesNote(hasUnsavedChanges: hasUnsavedChanges)
            if summary.isClean {
                self = .clean(summary, note: note)
            } else {
                let offersPassword = report.failures.contains {
                    $0.error == .passwordRequired || $0.error == .wrongPassword
                }
                self = .problems(summary, note: note, offersPassword: offersPassword)
            }
        }
    }

    /// Test Archive reads the archive file on disk, never the window's unsaved edits; the result says so.
    static func unsavedChangesNote(hasUnsavedChanges: Bool) -> String? {
        guard hasUnsavedChanges else { return nil }
        return String(localized: "Tested the saved file. Unsaved changes aren’t included.",
                      comment: "Test Archive result (alert or sheet): under the result when the archive has unsaved changes. The test reads the archive file on disk.")
    }

    /// The clean alert's informative text: the coverage line, then the unsaved-changes note if any.
    static func cleanAlertText(_ summary: ArchiveTestSummary, note: String?) -> String {
        [summary.coverageLine, note].compactMap { $0 }.joined(separator: "\n\n")
    }

    /// The error alert's informative text when a save's test couldn't read the original and so refused the
    /// save: the error's own text (if any), then "Not saved…" (`TestBeforeReplaceSettings.notSavedLine`).
    static func refusedSaveErrorText(_ informativeText: String) -> String {
        [informativeText, TestBeforeReplaceSettings.notSavedLine].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    /// "Extract Undamaged Items…" on the result sheet (App/Shared, the iOS app's too).
    typealias UndamagedExtraction = ArchiveUndamagedExtraction

    static func undamagedExtraction(_ summary: ArchiveTestSummary, testedEntries: [ArchiveEntry],
                                    hasUnsavedChanges: Bool, testedWindowsReader: Bool) -> UndamagedExtraction {
        UndamagedExtraction(summary, testedEntries: testedEntries, hasUnsavedChanges: hasUnsavedChanges,
                            testedWindowsReader: testedWindowsReader)
    }

    /// What a test with a password the user just entered says about it.
    enum EnteredPasswordVerdict: Equatable {
        /// The test read with it: Remember in Keychain keeps it, and the result shows.
        case right
        /// A password error was thrown, or every failure is `.wrongPassword` and no entry read (a zip opens
        /// without a password; only its encrypted entries tell): the password sheet again, "Wrong password.
        /// Try again.".
        case wrong
        /// Some entries failed with `.wrongPassword`, but entries read or failed otherwise (zip entries can
        /// use different passwords): the result shows, with Enter Password…; nothing is kept.
        case partly
        /// Cancelled, or another error: nothing is kept, and the result shows as without a password.
        case unknown
    }

    static func enteredPasswordVerdict(_ result: Result<ArchiveTestReport, any Error>,
                                       isCancelled: Bool) -> EnteredPasswordVerdict {
        guard !isCancelled else { return .unknown }
        switch result {
        case .failure(ArchiveError.wrongPassword), .failure(ArchiveError.passwordRequired):
            return .wrong
        case .failure:
            return .unknown
        case .success(let report):
            // The report can't tell encrypted entries from plain ones: "it opened nothing" only when nothing
            // read and every failure is a wrong password.
            let wrongRows = report.failures.filter { $0.error == .wrongPassword }.count
            if wrongRows == 0 { return .right }
            return wrongRows == report.failures.count && report.checkedCount == 0 ? .wrong : .partly
        }
    }
}
