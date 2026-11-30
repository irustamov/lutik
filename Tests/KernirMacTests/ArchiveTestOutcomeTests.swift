import Foundation
import Testing
@testable import Kernir
import KernirCore

/// File > Test Archive's decision once the engine's test ends: nothing (cancelled), the password prompt, the
/// error alert, the clean alert or the result sheet, and the note about unsaved changes.
struct ArchiveTestOutcomeTests {
    private static let clean = ArchiveTestReport(checkedCount: 3, failures: [], notChecked: [],
                                                 coverage: .dataChecksums)
    private static let damaged = ArchiveTestReport(
        checkedCount: 2,
        failures: [ArchiveTestFailure(path: "a.txt", error: .corrupted("ZIP bad CRC"), sameBlockPaths: [])],
        notChecked: [], coverage: .dataChecksums)
    private static let locked = ArchiveTestReport(
        checkedCount: 2,
        failures: [ArchiveTestFailure(path: "secret.txt", error: .passwordRequired, sameBlockPaths: [])],
        notChecked: [], coverage: .dataChecksums)
    private static let wrongPassword = ArchiveTestReport(
        checkedCount: 2,
        failures: [ArchiveTestFailure(path: "secret.txt", error: .wrongPassword, sameBlockPaths: [])],
        notChecked: [], coverage: .dataChecksums)
    /// Every entry failed with a wrong password, none read: the password opened nothing.
    private static let allWrongPassword = ArchiveTestReport(
        checkedCount: 0,
        failures: [ArchiveTestFailure(path: "a.txt", error: .wrongPassword, sameBlockPaths: []),
                   ArchiveTestFailure(path: "b.txt", error: .wrongPassword, sameBlockPaths: [])],
        notChecked: [], coverage: .dataChecksums)
    /// Nothing read, but not every failure is a wrong password: one entry may have decrypted and be damaged.
    private static let wrongPasswordAndDamage = ArchiveTestReport(
        checkedCount: 0,
        failures: [ArchiveTestFailure(path: "a.txt", error: .wrongPassword, sameBlockPaths: []),
                   ArchiveTestFailure(path: "b.txt", error: .corrupted("ZIP bad CRC"), sameBlockPaths: [])],
        notChecked: [], coverage: .dataChecksums)
    private static let truncated = ArchiveTestReport(checkedCount: 1, failures: [], notChecked: ["b.txt"],
                                                     coverage: .headersOnly)

    private func outcome(_ result: Result<ArchiveTestReport, any Error>, isCancelled: Bool = false,
                         hasUnsavedChanges: Bool = false, refusedSave: Bool = false) -> ArchiveTestOutcome {
        ArchiveTestOutcome(result: result, isCancelled: isCancelled, archiveName: "x.zip", format: .zip,
                           hasUnsavedChanges: hasUnsavedChanges, refusedSave: refusedSave, appName: "Lutik")
    }

    @Test func cleanReportIsTheAlert() throws {
        guard case .clean(let summary, let note) = outcome(.success(Self.clean)) else {
            Issue.record("expected .clean")
            return
        }
        #expect(summary == ArchiveTestSummary(report: Self.clean, archiveName: "x.zip", format: .zip,
                                              appName: "Lutik"))
        #expect(note == nil)
    }

    @Test func damageIsTheSheetWithoutPassword() {
        guard case .problems(let summary, let note, let offersPassword) = outcome(.success(Self.damaged)) else {
            Issue.record("expected .problems")
            return
        }
        #expect(!summary.isClean)
        #expect(summary.rows.map(\.path) == ["a.txt"])
        #expect(note == nil)
        #expect(!offersPassword)
    }

    @Test func notCheckedItemsAreTheSheet() {
        guard case .problems(_, _, let offersPassword) = outcome(.success(Self.truncated)) else {
            Issue.record("expected .problems")
            return
        }
        #expect(!offersPassword)
    }

    @Test func passwordRequiredRowsOfferAPassword() {
        guard case .problems(_, _, let offersPassword) = outcome(.success(Self.locked)) else {
            Issue.record("expected .problems")
            return
        }
        #expect(offersPassword)
    }

    /// Entries the password didn't open (a stale or wrong one, or a zip whose entries use another password)
    /// are listed, and another password can be tried.
    @Test func wrongPasswordRowsOfferAPassword() {
        guard case .problems(let summary, _, let offersPassword) = outcome(.success(Self.wrongPassword)) else {
            Issue.record("expected .problems")
            return
        }
        #expect(summary.rows.map(\.path) == ["secret.txt"])
        #expect(offersPassword)
    }

    @Test func cancellationIsQuiet() {
        guard case .cancelled = outcome(.failure(CancellationError())) else {
            Issue.record("expected .cancelled for CancellationError")
            return
        }
        guard case .cancelled = outcome(.failure(ArchiveError.cancelled)) else {
            Issue.record("expected .cancelled for ArchiveError.cancelled")
            return
        }
    }

    /// A reader that ignored the cancellation still returns a report: nothing shows.
    @Test func aReportAfterCancelIsQuiet() {
        guard case .cancelled = outcome(.success(Self.damaged), isCancelled: true) else {
            Issue.record("expected .cancelled")
            return
        }
    }

    /// A missing password asks for one with no error; a wrong one says so ("Wrong password. Try again.").
    @Test func passwordBeforeAnyEntryAsksForOne() {
        guard case .needsPassword(let required) = outcome(.failure(ArchiveError.passwordRequired)) else {
            Issue.record("expected .needsPassword for .passwordRequired")
            return
        }
        #expect(!required)
        guard case .needsPassword(let wrong) = outcome(.failure(ArchiveError.wrongPassword)) else {
            Issue.record("expected .needsPassword for .wrongPassword")
            return
        }
        #expect(wrong)
    }

    /// A password the user entered is right once the test read with it: no password error thrown, no entry
    /// failing for a wrong password (a zip opens without one; only its encrypted entries tell).
    @Test func enteredPasswordIsRightWithoutPasswordFailures() {
        #expect(ArchiveTestOutcome.enteredPasswordVerdict(.success(Self.clean), isCancelled: false) == .right)
        #expect(ArchiveTestOutcome.enteredPasswordVerdict(.success(Self.damaged), isCancelled: false) == .right)
        #expect(ArchiveTestOutcome.enteredPasswordVerdict(.success(Self.truncated), isCancelled: false) == .right)
    }

    @Test func enteredPasswordIsWrongOnPasswordErrors() {
        #expect(ArchiveTestOutcome.enteredPasswordVerdict(.success(Self.allWrongPassword), isCancelled: false) == .wrong)
        #expect(ArchiveTestOutcome.enteredPasswordVerdict(.failure(ArchiveError.wrongPassword), isCancelled: false) == .wrong)
        #expect(ArchiveTestOutcome.enteredPasswordVerdict(.failure(ArchiveError.passwordRequired), isCancelled: false) == .wrong)
    }

    /// Some entries read and others failed with a wrong password (zip entries can use different passwords):
    /// the results show, and the password isn't kept. So is a report where not every failure is a wrong
    /// password, even with nothing read.
    @Test func enteredPasswordIsPartlyRightWithSomeEntriesRead() {
        #expect(ArchiveTestOutcome.enteredPasswordVerdict(.success(Self.wrongPassword), isCancelled: false) == .partly)
        #expect(ArchiveTestOutcome.enteredPasswordVerdict(.success(Self.wrongPasswordAndDamage), isCancelled: false) == .partly)
    }

    /// Cancelled, or another error: nothing tells whether the password is right.
    @Test func enteredPasswordIsUnknownOtherwise() {
        #expect(ArchiveTestOutcome.enteredPasswordVerdict(.success(Self.clean), isCancelled: true) == .unknown)
        #expect(ArchiveTestOutcome.enteredPasswordVerdict(.success(Self.wrongPassword), isCancelled: true) == .unknown)
        #expect(ArchiveTestOutcome.enteredPasswordVerdict(.failure(CancellationError()), isCancelled: false) == .unknown)
        #expect(ArchiveTestOutcome.enteredPasswordVerdict(.failure(ArchiveError.io("gone")), isCancelled: false) == .unknown)
    }

    @Test func otherErrorsAreTheErrorAlert() {
        guard case .failed(let error) = outcome(.failure(ArchiveError.corrupted("bad header"))) else {
            Issue.record("expected .failed")
            return
        }
        #expect(error as? ArchiveError == .corrupted("bad header"))
    }

    @Test func unsavedChangesAddTheNote() {
        let note = ArchiveTestOutcome.unsavedChangesNote(hasUnsavedChanges: true)
        #expect(note == String(localized: "Tested the saved file. Unsaved changes aren’t included.",
                               comment: "Test Archive result (alert or sheet): under the result when the archive has unsaved changes. The test reads the archive file on disk."))
        #expect(ArchiveTestOutcome.unsavedChangesNote(hasUnsavedChanges: false) == nil)

        guard case .clean(_, let cleanNote) = outcome(.success(Self.clean), hasUnsavedChanges: true),
              case .problems(_, let problemsNote, _) = outcome(.success(Self.damaged), hasUnsavedChanges: true) else {
            Issue.record("expected .clean and .problems")
            return
        }
        #expect(cleanNote == note)
        #expect(problemsNote == note)
    }

    /// A save's test of the original that kept it: the result says nothing was saved and names Save As…, in
    /// place of the unsaved-changes note.
    @Test func refusedSaveSaysNotSavedUseSaveAs() {
        let note = TestBeforeReplaceSettings.notSavedUseSaveAsNote
        #expect(note == String(localized: "Not saved: the original was kept. To keep your changes, use Save As…",
                               table: "Shared",
                               comment: "Mac, the result of the test a Save ran on the original archive before replacing it: the test found problems, so nothing was saved and the original archive is unchanged. Save As… is the File menu command that writes the edits to a new file."))
        guard case .problems(_, let damageNote, _) = outcome(.success(Self.damaged), hasUnsavedChanges: true,
                                                             refusedSave: true),
              case .problems(_, let truncatedNote, _) = outcome(.success(Self.truncated), hasUnsavedChanges: true,
                                                                refusedSave: true) else {
            Issue.record("expected .problems")
            return
        }
        #expect(damageNote == note)
        #expect(truncatedNote == note)
    }

    /// A refused save with nothing unsaved (the edits already on disk): only "Not saved: the original was
    /// kept.", without the Save As… advice.
    @Test func refusedSaveWithoutUnsavedChangesSaysOnlyNotSaved() {
        guard case .problems(_, let note, _) = outcome(.success(Self.damaged), hasUnsavedChanges: false,
                                                       refusedSave: true) else {
            Issue.record("expected .problems")
            return
        }
        #expect(note == TestBeforeReplaceSettings.notSavedLine)
    }

    /// File > Test Archive (no save waiting): the unsaved-changes note, or none; never "Not saved…".
    @Test func manualTestDoesNotSayNotSaved() {
        guard case .problems(_, let editedNote, _) = outcome(.success(Self.damaged), hasUnsavedChanges: true),
              case .problems(_, let savedNote, _) = outcome(.success(Self.truncated)) else {
            Issue.record("expected .problems")
            return
        }
        #expect(editedNote == ArchiveTestOutcome.unsavedChangesNote(hasUnsavedChanges: true))
        #expect(editedNote != TestBeforeReplaceSettings.notSavedUseSaveAsNote)
        #expect(savedNote == nil)
    }

    /// An original the save's test couldn't read: the error alert's text, then "Not saved…".
    @Test func refusedSaveErrorTextAddsNotSaved() {
        let line = TestBeforeReplaceSettings.notSavedLine
        #expect(ArchiveTestOutcome.refusedSaveErrorText("") == line)
        #expect(ArchiveTestOutcome.refusedSaveErrorText("Try again.") == "Try again.\n\n" + line)
    }

    @Test func cleanAlertTextIsCoverageThenNote() {
        let summary = ArchiveTestSummary(report: Self.clean, archiveName: "x.zip", format: .zip, appName: "Lutik")
        #expect(ArchiveTestOutcome.cleanAlertText(summary, note: nil) == summary.coverageLine)
        #expect(ArchiveTestOutcome.cleanAlertText(summary, note: "Note.") == summary.coverageLine + "\n\nNote.")
    }
}

/// File > Test Archive has no key equivalent.
@MainActor
@Test func fileMenuHasTestArchive() throws {
    let menu = MainMenu.fileMenu()
    let item = try #require(menu.items.first { $0.action == #selector(ArchiveWindowController.testArchive(_:)) })
    #expect(item.title == String(localized: "Test Archive",
                                 comment: "File menu command: reads every item of the archive file to find damaged ones."))
    #expect(item.keyEquivalent.isEmpty)
}
