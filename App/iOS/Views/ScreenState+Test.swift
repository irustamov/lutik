import Foundation
import KernirCore
import UIKit

/// Test Archive's sheet: the result when something couldn't be read, or the password prompt.
struct ArchiveTestSheet: Identifiable {
    enum Content {
        /// `ArchiveTestResultView`. `note`: "Tested the saved file…" (`ArchiveTestOutcome.unsavedChangesNote`),
        /// or "Not saved…" after Save's test of the original (`TestBeforeReplaceSettings.notSavedUseSaveACopyNote`).
        case result(ArchiveTestSummary, note: String?, offersPassword: Bool)
        /// The app's `PasswordSheet`; a password that opens the archive file tests it again.
        case password
    }

    /// A new one each time: switching from the result to the password prompt replaces the sheet.
    let id = UUID()
    let content: Content
    /// The reader tested: Enter Password… opens its file again.
    let reader: any ArchiveReading
    /// The result's "Extract Undamaged Items…": hidden, disabled with its note, or the paths it extracts.
    var undamaged = ArchiveUndamagedExtraction.unavailable
    /// The window's model as the test began, when `reader` was its own reader; nil for a retest with a
    /// password the user entered.
    var tested: TestedArchiveModel?
    /// Under an enabled "Extract Undamaged Items…" tapped while a save or another task ran: try again.
    var undamagedBusyNote: String?
}

/// Extract Undamaged Items… tapped: the paths to extract, once the result sheet has gone and a folder is
/// picked in Files, and the model as tested.
struct UndamagedExtractionRequest {
    let paths: [String]
    let tested: TestedArchiveModel
}

/// Test Archive's state in `ScreenState` (`archiveTest`).
struct ArchiveTestFlow {
    /// The result or password sheet, up once the progress sheet has gone (`canShowTestSheet`).
    var sheet: ArchiveTestSheet?
    /// Why the last typed password was rejected.
    var passwordError: String?
    /// The reader the typed password opened: tested once the password sheet has gone (`testSheetDidDismiss`).
    var pendingReader: (any ArchiveReading)?
    /// The typed password `pendingReader` opened, kept in the Keychain only once its test reads with it.
    var pendingPassword: EnteredTestPassword?
    /// The test running, under the progress sheet, until it has ended: one at a time (`canTestArchive`). A save
    /// starting or the document going cancels it (`cancelArchiveTest`). Tests await it.
    var task: Task<Void, Never>?
    /// Bumped by `cancelArchiveTest`: a typed password whose open ends after it doesn't test.
    var generation = 0
    /// Extract Undamaged Items… waiting for the result sheet to go and a folder to be picked
    /// (`awaitsUndamagedFolder`, `extractUndamagedItems(to:)`).
    var undamagedExtraction: UndamagedExtractionRequest?
}

/// A password the user typed for Test Archive, and whether Remember in Keychain was on.
struct EnteredTestPassword {
    let password: String
    let remember: Bool
}

/// One test's end: what the engine returned or threw, and whether Cancel was pressed meanwhile.
struct ArchiveTestRun: Sendable {
    let result: Result<ArchiveTestReport, any Error>
    let isCancelled: Bool
}

/// Test Archive (the title menu, File > Test Archive on iPad): reads every entry of the archive file on disk
/// under the progress sheet, then shows the result (`ArchiveTestOutcome`). Tests the saved file: unsaved
/// edits aren't in it, and the result says so.
extension ScreenState {
    /// Test Archive can start: the archive is listed from a file, and nothing is in the way, as for Info
    /// (`canShowInfo`): no save (nor one pending, `isSavePending`) or Text Encoding reopen, no conflict questions,
    /// no other operation, no Extract Here picker, no test sheet already up, and no test started (two taps before
    /// its progress sheet is up).
    var canTestArchive: Bool {
        model?.reader != nil && canShowInfo && !isSavePending && archiveTest.sheet == nil && archiveTest.task == nil
    }

    func testArchive() async {
        guard canTestArchive, let model, let reader = model.reader else { return }
        await startTest(reader, tested: TestedArchiveModel(model)).value
    }

    /// Starts `reader`'s test as `archiveTest.task`, which a save or the document going cancels.
    /// `tested`: the window's model, when `reader` is its own reader (`ArchiveTestSheet.tested`).
    /// `beforeReplacing`: a save over the original waits for this test (`testBeforeReplacing`).
    private func startTest(_ reader: any ArchiveReading, entered: EnteredTestPassword? = nil,
                           tested: TestedArchiveModel? = nil,
                           beforeReplacing: (@MainActor (TestBeforeReplaceSettings.Verdict) -> Void)? = nil)
        -> Task<Void, Never> {
        // A request an earlier result left behind (its picker never came up) mustn't follow this test's sheet.
        archiveTest.undamagedExtraction = nil
        let task = Task { await runTest(reader, entered: entered, tested: tested, beforeReplacing: beforeReplacing) }
        archiveTest.task = task
        return task
    }

    /// A save has started (it may replace the file being read), or the document goes
    /// (`ArchiveDocumentViewController.removeContent`): the running test ends quietly, and a password that
    /// opened the archive no longer tests it.
    func cancelArchiveTest() {
        archiveTest.generation += 1
        archiveTest.task?.cancel()
        archiveTest.pendingReader = nil
        archiveTest.pendingPassword = nil
        archiveTest.undamagedExtraction = nil
    }

    /// A save has started (`saveDidStart`): the test ends as for `cancelArchiveTest`, and a result sheet up
    /// goes too, as it describes the file before the save. The password prompt stays.
    func cancelArchiveTestForSave() {
        cancelArchiveTest()
        if case .result? = archiveTest.sheet?.content { archiveTest.sheet = nil }
    }

    /// Save's test of the original it would replace (ScreenState+TestBeforeReplace.swift): Test Archive's run,
    /// as `archiveTest.task`, so a save starting, the window going to the background or going cancels it.
    /// A refused save (`Verdict.keepOriginal`: damage, items never reached, or an original that couldn't be
    /// read) shows its result, saying nothing was saved; a clean test shows nothing. The verdict is told
    /// before the task has ended, and the caller resumes after it has, so the save that follows
    /// (`saveDidStart`) finds no test to cancel.
    func testBeforeReplacing(_ reader: any ArchiveReading,
                             tested: TestedArchiveModel?) async -> TestBeforeReplaceSettings.Verdict {
        await withCheckedContinuation { continuation in
            _ = startTest(reader, tested: tested, beforeReplacing: { continuation.resume(returning: $0) })
        }
    }

    /// Runs `reader`'s test off the main actor with "Testing “x”…" and Cancel up; Cancel ends quietly.
    /// - Parameter entered: the password the user typed for this test: kept in the Keychain only once the
    ///   test read with it; a wrong one asks again (`ArchiveTestOutcome.enteredPasswordVerdict`).
    /// - Parameter beforeReplacing: told the verdict, exactly once (`testBeforeReplacing`).
    private func runTest(_ reader: any ArchiveReading, entered: EnteredTestPassword?,
                         tested: TestedArchiveModel?,
                         beforeReplacing: (@MainActor (TestBeforeReplaceSettings.Verdict) -> Void)? = nil) async {
        // The test has ended: another can start (`canTestArchive`).
        defer { archiveTest.task = nil }
        let name = self.name
        let hasUnsavedChanges = hasChanges
        let title = String(localized: "Testing “\(name)”…",
                           comment: "Title of the progress sheet while Test Archive reads every item. %@ = the archive's name.")
        guard let run = try? await perform(title, { progress in
            let result: Result<ArchiveTestReport, any Error>
            do {
                result = .success(try await Self.engineTest(reader, progress: progress))
            } catch {
                result = .failure(error)
            }
            return ArchiveTestRun(result: result, isCancelled: Task.isCancelled)
        }) else {
            beforeReplacing?(.cancelled)
            return
        }
        // A save or the document going during the progress sheet's minimum time, after the read ended,
        // cancels this task, not the read's.
        let cancelled = run.isCancelled || Task.isCancelled
        if let beforeReplacing {
            let verdict = TestBeforeReplaceSettings.verdict(run.result, isCancelled: cancelled)
            if verdict == .keepOriginal {
                showTestOutcome(ArchiveTestOutcome(result: run.result, isCancelled: cancelled, archiveName: name,
                                                   format: reader.format, hasUnsavedChanges: hasUnsavedChanges,
                                                   refusedSave: true),
                                reader: reader, tested: tested, refusedSave: true)
            }
            beforeReplacing(verdict)
            return
        }
        if let entered {
            switch ArchiveTestOutcome.enteredPasswordVerdict(run.result, isCancelled: cancelled) {
            case .wrong:
                askForTestPassword(reader, error: Self.wrongTestPasswordMessage)
                return
            case .right:
                if entered.remember {
                    KeychainPasswordStore.save(entered.password, for: reader.url, service: document.keychainService)
                }
            case .partly, .unknown:
                break
            }
        }
        showTestOutcome(ArchiveTestOutcome(result: run.result, isCancelled: cancelled, archiveName: name,
                                           format: reader.format, hasUnsavedChanges: hasUnsavedChanges),
                        reader: reader, tested: tested)
    }

    /// Nonisolated: the engine reads the whole archive off the main actor.
    nonisolated private static func engineTest(_ reader: any ArchiveReading,
                                               progress: ArchiveProgressHandler?) async throws -> ArchiveTestReport {
        try await reader.test(progress: progress)
    }

    /// `tested`: the window's model as the test began, when `reader` was its own (Extract Undamaged Items…).
    /// `refusedSave`: Save's test of the original (`testBeforeReplacing`) refused the save (damage, items never
    /// reached, or an original that couldn't be read), which left the edits unsaved: no "Extract Undamaged
    /// Items…" at all, not even disabled, and "Couldn't test" says nothing was saved.
    func showTestOutcome(_ outcome: ArchiveTestOutcome, reader: any ArchiveReading,
                         tested: TestedArchiveModel? = nil, refusedSave: Bool = false) {
        archiveTest.undamagedExtraction = nil
        switch outcome {
        case .cancelled:
            return
        case .failed(let error):
            if refusedSave {
                alert = AlertContent(title: couldNotTestTitle,
                                     message: [error.localizedDescription, TestBeforeReplaceSettings.notSavedLine]
                                         .joined(separator: "\n\n"))
            } else {
                report(error, title: couldNotTestTitle)
            }
        case .needsPassword(let wrongPassword):
            askForTestPassword(reader, error: wrongPassword ? Self.wrongTestPasswordMessage : nil)
        case .clean(let summary, let note):
            // Alerts wait for the progress sheet to have gone (`canShowAlert`).
            alert = AlertContent(title: summary.title,
                                 message: ArchiveTestOutcome.cleanAlertText(summary, note: note))
        case .problems(let summary, let note, let offersPassword):
            // The tested file's own listing: the model's may hold edits (`note` says so) the test never read.
            archiveTest.sheet = ArchiveTestSheet(
                content: .result(summary, note: note, offersPassword: offersPassword), reader: reader,
                undamaged: refusedSave
                    ? .unavailable
                    : undamagedExtraction(summary, testedEntries: reader.entries, note: note, tested: tested),
                tested: tested)
        }
    }

    /// "Couldn't test “x”": the test couldn't read the archive at all, or Save's couldn't start.
    var couldNotTestTitle: String {
        String(localized: "Couldn't test “\(name)”",
               comment: "Alert title when Test Archive couldn't read the archive at all, or a Save's test of the original couldn't start. %@ = the archive's name.")
    }

    /// Another task (a preview, a share, an extraction) keeps this one from starting now.
    var otherTaskMessage: String {
        String(localized: "Wait for the other task to finish, then try again.",
               comment: "Test Archive result sheet, under Extract Undamaged Items…, or an alert after its folder was picked, or the “Couldn't test” alert after Test and Save: another task (a preview, a share, an extraction) is still running.")
    }

    /// The test sheet can be up: one is asked for, and the progress sheet is neither asked for nor still going
    /// away, as for the alerts (`canShowAlert`). `FolderScreen` adds the level being on screen.
    var canShowTestSheet: Bool {
        archiveTest.sheet != nil && activeProgress == nil && !isProgressSheetShown
    }

    // MARK: - Extract Undamaged Items

    /// The result's offer, as on the Mac. Unsaved: the outcome's `note`, the model's edits, or a model other
    /// than `tested` or changed since (`TestedArchiveModel.isCurrent`). `tested` nil: the test read with a
    /// reader of its own (Enter Password…).
    func undamagedExtraction(_ summary: ArchiveTestSummary, testedEntries: [ArchiveEntry], note: String?,
                             tested: TestedArchiveModel?) -> ArchiveUndamagedExtraction {
        let isCurrent = tested?.isCurrent(model) ?? true
        return ArchiveUndamagedExtraction(summary, testedEntries: testedEntries,
                                          hasUnsavedChanges: note != nil || hasChanges || !isCurrent,
                                          testedWindowsReader: tested != nil)
    }

    /// Why Extract Undamaged Items… can't go ahead now; nil when it can. The screen must still show the archive
    /// as `tested` (the same model, no save adopted and no edit since): Extract writes the model's items, so
    /// anything else would extract what the test never read (`needsSaveNote`). And Extract must be able to
    /// start: not while saving, reading again or running another task (a busy message, try again).
    func undamagedExtractionRefusal(_ tested: TestedArchiveModel) -> String? {
        if hasChanges || !tested.isCurrent(model) { return ArchiveUndamagedExtraction.needsSaveNote }
        if isBusy { return busyMessage }
        if !canExtract { return otherTaskMessage }
        return nil
    }

    /// Extract Undamaged Items… on the result sheet: the sheet goes, and once it has gone (`awaitsUndamagedFolder`)
    /// the Files folder picker asks where, as Extract does. The paths are the model's files and empty folders
    /// among the offer's (`ArchiveModel.undamagedPathsToExtract`). The sheet stays when the archive no longer is
    /// as tested (the button disabled with its note), while busy (enabled, with a note to try again), or when the
    /// model lists none of the paths (the button goes).
    /// - Returns: the paths to extract; nil when nothing is asked for.
    @discardableResult
    func extractUndamagedItems() -> [String]? {
        guard var sheet = archiveTest.sheet, case .result = sheet.content, case .paths(let offered) = sheet.undamaged,
              let tested = sheet.tested, let model else { return nil }
        if let refusal = undamagedExtractionRefusal(tested) {
            if refusal == ArchiveUndamagedExtraction.needsSaveNote {
                sheet.undamaged = .needsSave
            } else {
                sheet.undamagedBusyNote = refusal
            }
            archiveTest.sheet = sheet
            return nil
        }
        let paths = model.undamagedPathsToExtract(offered).sorted()
        // An empty request would mean everything.
        guard !paths.isEmpty else {
            sheet.undamaged = .unavailable
            archiveTest.sheet = sheet
            return nil
        }
        archiveTest.undamagedExtraction = UndamagedExtractionRequest(paths: paths, tested: tested)
        archiveTest.sheet = nil
        return paths
    }

    /// The result sheet has gone after Extract Undamaged Items…: the level brings up the Files folder picker.
    var awaitsUndamagedFolder: Bool {
        archiveTest.sheet == nil && archiveTest.undamagedExtraction != nil
    }

    /// The folder picker was cancelled or failed: nothing is extracted.
    func cancelUndamagedExtraction() {
        archiveTest.undamagedExtraction = nil
    }

    /// A turn after the level's Files picker went without handing over a folder or a cancel, or never came up
    /// (`FolderScreen`): a request still waiting on it is dropped, so no later sheet brings up a picker for it.
    func undamagedPickerDidClose() {
        if awaitsUndamagedFolder { cancelUndamagedExtraction() }
    }

    /// A folder picked for Extract Undamaged Items…: Extract's own flow (conflict questions, progress sheet,
    /// the model's staged extraction), only while the archive is still as tested, now and once the conflict
    /// questions are answered (`extract(_:to:unless:)`).
    func extractUndamagedItems(to folder: URL) async {
        await extractUndamagedItems(takeUndamagedExtraction(), to: folder)
    }

    /// The request a folder was picked for, taken at once (before the picker's safety net,
    /// `undamagedPickerDidClose`, can drop it): nothing is waiting any more.
    func takeUndamagedExtraction() -> UndamagedExtractionRequest? {
        defer { archiveTest.undamagedExtraction = nil }
        return archiveTest.undamagedExtraction
    }

    /// `extractUndamagedItems(to:)` with the request taken when the folder was picked. None (dropped while the
    /// picker was up: a save, the document going): nothing is extracted, and the alert says to test again.
    func extractUndamagedItems(_ request: UndamagedExtractionRequest?, to folder: URL) async {
        guard let request else {
            alert = AlertContent(title: String(localized: "Couldn't extract"),
                                 message: ArchiveUndamagedExtraction.needsSaveNote)
            return
        }
        await extract(request.paths, to: folder,
                      unless: { [weak self] in self?.undamagedExtractionRefusal(request.tested) })
    }

    /// Copy Report: the whole result as text.
    func copyTestReport(_ summary: ArchiveTestSummary) {
        Self.pasteboard.string = summary.reportText
    }

    /// Why the prompt is up again: the password was wrong.
    private static var wrongTestPasswordMessage: String { ArchiveError.wrongPassword.localizedDescription }

    /// Enter Password…, or a test that needed a password before any entry: the password prompt replaces the
    /// result sheet. `error`: the password the archive has, or the one just typed, is wrong.
    func askForTestPassword(_ reader: any ArchiveReading, error: String? = nil) {
        archiveTest.passwordError = error
        archiveTest.sheet = ArchiveTestSheet(content: .password, reader: reader)
    }

    /// Open on the password prompt: a password that opens the archive file closes the prompt, and the test
    /// runs again once it has gone. A wrong one keeps the prompt up with the error; another failure shows
    /// its alert. `remember` saves the password in the Keychain once the test has read with it: a zip opens
    /// without a password, whatever its encrypted entries use.
    func testWithPassword(_ password: String, remember: Bool) async {
        guard let sheet = archiveTest.sheet, case .password = sheet.content else { return }
        let reader = sheet.reader
        let generation = archiveTest.generation
        do {
            let reopened = try await document.engine.openWithNameEncoding(reader.url, password, reader.nameEncoding)
            // A save started or the document went meanwhile (`cancelArchiveTest`): the password doesn't test.
            guard archiveTest.sheet?.id == sheet.id, archiveTest.generation == generation else { return }
            archiveTest.pendingReader = reopened
            archiveTest.pendingPassword = EnteredTestPassword(password: password, remember: remember)
            archiveTest.sheet = nil
        } catch ArchiveError.wrongPassword, ArchiveError.passwordRequired {
            archiveTest.passwordError = Self.wrongTestPasswordMessage
        } catch {
            guard archiveTest.sheet?.id == sheet.id else { return }
            archiveTest.sheet = nil
            report(error, title: String(localized: "Couldn't test “\(name)”"))
        }
    }

    /// Done on the result sheet, Cancel on the password prompt, or the sheet swiped down.
    /// A password that already opened the archive still tests once the sheet has gone.
    func closeTestSheet() {
        archiveTest.sheet = nil
    }

    /// The test sheet has gone (`FolderScreen`): a password that opened the archive tests it now, so the
    /// progress sheet doesn't come up while the prompt still goes away. Not over a save, Text Encoding's
    /// reopen or another operation that started meanwhile (`canTestArchive`): the password is dropped then.
    func testSheetDidDismiss() {
        guard archiveTest.sheet == nil, let reader = archiveTest.pendingReader else { return }
        let entered = archiveTest.pendingPassword
        archiveTest.pendingReader = nil
        archiveTest.pendingPassword = nil
        guard canTestArchive else { return }
        _ = startTest(reader, entered: entered)
    }
}
