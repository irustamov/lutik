import AppKit
import KernirCore
import SwiftUI

/// File > Test Archive: reads every entry of the archive file on disk under the progress sheet, then shows
/// the result (`ArchiveTestOutcome`).
extension ArchiveActions {
    /// An archive with a file on disk is open, and no operation, sheet or test is up: a cancelled test's read
    /// may still be finishing after its sheet went.
    var canTestArchive: Bool {
        guard let document, document.fileURL != nil, document.state.model?.reader != nil,
              !document.state.isBusy, testTask == nil else { return false }
        return hasNoSheet
    }

    /// File > Test Archive. Tests the saved file: unsaved edits aren't in it, and the result says so.
    func testArchive() {
        guard canTestArchive, let model = document?.state.model, let reader = model.reader else { return }
        runTest(reader, testedModel: TestedArchiveModel(model))
    }

    /// Runs `reader`'s test off the main actor with "Testing “x”…" and Cancel up; Cancel ends quietly, and so
    /// does a save that puts up its own progress sheet meanwhile (it may replace the file being read).
    /// - Parameter entered: the password the user entered for this test: kept in the Keychain only once the
    ///   test read with it; a wrong one asks again (`ArchiveTestOutcome.enteredPasswordVerdict`). A save
    ///   started after it was entered drops this retest with a beep.
    /// - Parameter testedModel: the window's model as the test began, when `reader` is its own reader; nil for
    ///   any other (a retest's, opened with `entered`): Extract Undamaged Items… only reads with the model's.
    /// - Parameter beforeReplacing: a save over the original waits for the test (`ArchiveDocument`): told the
    ///   verdict, always, exactly once. A test that keeps the original (damage, items never reached, or an
    ///   unreadable original) shows its result, saying the save didn't happen; a clean test shows nothing.
    ///   With another test still finishing (its sheet gone), there is no test: `.replace`.
    ///   (While an operation's sheet is up, `ArchiveDocument.save(to:)` refuses the save before it gets here.)
    func runTest(_ reader: any ArchiveReading, entered: EnteredTestPassword? = nil,
                 testedModel: TestedArchiveModel? = nil,
                 beforeReplacing: ((TestBeforeReplaceSettings.Verdict) -> Void)? = nil) {
        guard let document, !document.state.isBusy, testTask == nil else {
            if entered != nil { NSSound.beep() }
            // A save waiting on its test goes ahead untested, as it would without the setting.
            beforeReplacing?(.replace)
            return
        }
        let state = document.state
        let name = document.displayName ?? reader.url.lastPathComponent
        let editedAtStart = document.isDocumentEdited
        var operation = OperationProgress(title: String(localized: "Testing “\(name)”…",
                                                        comment: "Title of the progress sheet while File > Test Archive reads every item. %@ = the archive's name."),
                                          fraction: nil, cancel: nil)
        let id = operation.id
        let progress = state.progressHandler(for: id)
        let task = track { [weak self] in
            let result: Result<ArchiveTestReport, any Error>
            do {
                result = .success(try await Self.engineTest(reader, progress: progress))
            } catch {
                result = .failure(error)
            }
            // The read ended: another test may start (`canTestArchive`). Nothing below suspends.
            self?.testTask = nil
            // A save that put up its own sheet meanwhile cancelled the test (`stop(_:whenSheet:leaves:)`).
            let sheetWasOurs = state.progress?.id == id
            if sheetWasOurs { state.progress = nil }
            guard let self, sheetWasOurs else {
                beforeReplacing?(.cancelled)
                return
            }
            let isCancelled = Task.isCancelled
            // An edit made during the test (a watched file's Update) isn't in the file either.
            let hasUnsavedChanges = editedAtStart || self.document?.isDocumentEdited == true
            if let beforeReplacing {
                // Damage, items never reached, or an original that couldn't be read keep the original: the
                // result shows and says nothing was saved. A clean test shows nothing and the save goes on.
                let verdict = TestBeforeReplaceSettings.verdict(result, isCancelled: isCancelled)
                if verdict == .keepOriginal {
                    self.show(ArchiveTestOutcome(result: result, isCancelled: isCancelled, archiveName: name,
                                                 format: reader.format, hasUnsavedChanges: hasUnsavedChanges,
                                                 refusedSave: true),
                              reader: reader, testedModel: testedModel, refusedSave: true)
                }
                beforeReplacing(verdict)
                return
            }
            if let entered {
                switch ArchiveTestOutcome.enteredPasswordVerdict(result, isCancelled: isCancelled) {
                case .wrong:
                    self.askForTestPassword(reader, error: Self.wrongPasswordMessage)
                    return
                case .right:
                    if entered.remember {
                        KeychainPasswordStore.save(entered.password, for: reader.url, service: entered.keychainService)
                    }
                case .partly, .unknown:
                    break
                }
            }
            self.show(ArchiveTestOutcome(result: result, isCancelled: isCancelled, archiveName: name,
                                         format: reader.format, hasUnsavedChanges: hasUnsavedChanges),
                      reader: reader, testedModel: testedModel)
        }
        testTask = task
        operation.cancel = { task.cancel() }
        state.progress = operation
        Self.stop(task, whenSheet: id, leaves: state)
    }

    /// Cancels `task` once the progress sheet `id` is no longer the one up: a save replaced it. Its own
    /// progress updates keep watching; its end (the sheet gone) cancels a task that already ended.
    private static func stop(_ task: Task<Void, Never>, whenSheet id: UUID, leaves state: ArchiveWindowState) {
        withObservationTracking {
            _ = state.progress
        } onChange: {
            // Called before the change: read the new value on the next turn.
            Task { @MainActor in
                guard !task.isCancelled else { return }
                if state.progress?.id == id {
                    ArchiveActions.stop(task, whenSheet: id, leaves: state)
                } else {
                    task.cancel()
                }
            }
        }
    }

    private static var wrongPasswordMessage: String { String(localized: "Wrong password. Try again.") }

    /// Nonisolated: the engine reads the whole archive off the main actor.
    nonisolated private static func engineTest(_ reader: any ArchiveReading,
                                               progress: @escaping ArchiveProgressHandler) async throws -> ArchiveTestReport {
        try await reader.test(progress: progress)
    }

    /// `refusedSave`: a save's test of the original (`beforeReplacing`) kept the original; the error alert says
    /// nothing was saved (the result sheet says so through the outcome's note, and offers no Extract Undamaged
    /// Items…).
    private func show(_ outcome: ArchiveTestOutcome, reader: any ArchiveReading, testedModel: TestedArchiveModel?,
                      refusedSave: Bool = false) {
        guard let window else { return }
        switch outcome {
        case .cancelled:
            return
        case .failed(let error):
            guard refusedSave, let document else { return present(error) }
            window.whenNoSheetAttached {
                let alert = NSAlert(error: document.willPresentError(error))
                alert.informativeText = ArchiveTestOutcome.refusedSaveErrorText(alert.informativeText)
                alert.beginSheetModal(for: window)
            }
        case .needsPassword(let wrongPassword):
            askForTestPassword(reader, error: wrongPassword ? Self.wrongPasswordMessage : nil)
        case .clean(let summary, let note):
            window.whenNoSheetAttached {
                let alert = NSAlert()
                alert.messageText = summary.title
                alert.informativeText = ArchiveTestOutcome.cleanAlertText(summary, note: note)
                alert.beginSheetModal(for: window)
            }
        case .problems(let summary, let note, let offersPassword):
            let selectable = selectableTestPaths(summary.affectedPaths)
            // The tested file's own listing: the window's may hold edits (`note` says so) the test never read.
            let undamaged = undamagedExtraction(summary, testedEntries: reader.entries, note: note,
                                                tested: testedModel, refusedSave: refusedSave)
            let holder = TestSheetHolder()
            let sheet = ArchiveTestResultSheet(
                summary: summary, note: note, offersPassword: offersPassword,
                canSelectInWindow: !selectable.isEmpty,
                undamaged: undamaged,
                extractUndamaged: { [weak self, weak window] in
                    holder.end()
                    guard case .paths(let paths) = undamaged, let testedModel else { return }
                    // Extract… puts its folder panel on the window once this sheet is gone.
                    window?.whenNoSheetAttached {
                        // The window changed since the sheet came up: nothing to extract.
                        if self?.extractUndamagedItems(paths, tested: testedModel) == nil { NSSound.beep() }
                    }
                },
                copyReport: { [weak self] in
                    guard let pasteboard = self?.pasteboard else { return }
                    pasteboard.clearContents()
                    pasteboard.setString(summary.reportText, forType: .string)
                },
                selectInWindow: { [weak self] in
                    holder.end()
                    self?.selectTestPaths(summary.affectedPaths)
                },
                enterPassword: { [weak self] in
                    holder.end()
                    self?.askForTestPassword(reader)
                },
                done: { holder.end() })
            holder.begin(sheet, on: window)
        }
    }

    // MARK: - Select in Window

    /// The affected paths Select in Window selects: those the window's listing still has (unsaved edits may
    /// have renamed or removed some).
    func selectableTestPaths(_ affected: Set<String>) -> Set<String> {
        guard let model = document?.state.model else { return [] }
        return affected.filter { model.item(at: $0) != nil }
    }

    /// Selects the affected items the listing has, opening the folders they are in. Under a search, only the
    /// rows it shows (as when the search changes); a search that shows none of them clears first.
    func selectTestPaths(_ affected: Set<String>) {
        guard let state = document?.state, let model = state.model else { return }
        var paths = selectableTestPaths(affected)
        guard !paths.isEmpty else { return }
        if !state.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let shown = Set(model.items.filtered(matching: state.searchText).flattened().map(\.id))
            if paths.isDisjoint(with: shown) {
                // What the view does when the search clears (`ArchiveWindowView.applySearch`), done here so
                // the folders opened below stay open.
                if let expanded = state.expandedBeforeSearch {
                    state.expanded = ArchiveWindowView.expansionAfterSearch(restoring: expanded,
                                                                            renaming: state.renamingPath)
                    state.expandedBeforeSearch = nil
                }
                state.searchText = ""
            } else {
                paths.formIntersection(shown)
            }
        }
        for path in paths { state.expanded.formUnion(Self.folders(above: path)) }
        state.selection = paths
    }

    // MARK: - Extract Undamaged Items

    /// The result sheet's offer. Unsaved: the outcome's `note`, the document's edits, or a window model other
    /// than `tested` or changed since (`TestedArchiveModel.isCurrent`). `tested` nil: the test read with a
    /// reader of its own (Enter Password…). `refusedSave`: a save's test that kept the original; no offer (as on
    /// iOS), whose "Save or revert…" note would contradict the result's "Not saved…".
    func undamagedExtraction(_ summary: ArchiveTestSummary, testedEntries: [ArchiveEntry], note: String?,
                             tested: TestedArchiveModel?,
                             refusedSave: Bool = false) -> ArchiveTestOutcome.UndamagedExtraction {
        guard !refusedSave else { return .unavailable }
        let isCurrent = tested?.isCurrent(document?.state.model) ?? true
        let hasUnsavedChanges = note != nil || document?.isDocumentEdited != false || !isCurrent
        return ArchiveTestOutcome.undamagedExtraction(summary, testedEntries: testedEntries,
                                                      hasUnsavedChanges: hasUnsavedChanges,
                                                      testedWindowsReader: tested != nil)
    }

    /// The window still shows the archive as `tested` (the same model, unchanged and unsaved since, no unsaved
    /// edits), and Extract can start. Extract writes the window's items, so anything else would extract what
    /// the test never read.
    func canExtractUndamaged(_ tested: TestedArchiveModel) -> Bool {
        guard canExtract, let document, !document.isDocumentEdited,
              tested.isCurrent(document.state.model) else { return false }
        return true
    }

    /// Of `paths` (`ArchiveTestSummary.undamagedExtractionPaths`), those the window lists as a file or an empty
    /// folder, as the window spells them, each once (an NFC and an NFD spelling reach one item): Extract takes
    /// a folder with everything below it, which could include a damaged item.
    func undamagedPathsToExtract(_ paths: Set<String>) -> Set<String> {
        document?.state.model?.undamagedPathsToExtract(paths) ?? []
    }

    /// "Extract Undamaged Items…": Extract… with `paths`, asking where (as Extract… does), about conflicts, under
    /// the progress sheet, through the window's staged extraction. Nothing when the window no longer shows the
    /// archive as `tested`, now or once the folder panel and conflict alerts are answered, or no path is left
    /// (an empty request means everything).
    /// - Returns: the paths handed to Extract…; nil when it didn't start.
    @discardableResult
    func extractUndamagedItems(_ paths: Set<String>, tested: TestedArchiveModel) -> Set<String>? {
        guard canExtractUndamaged(tested) else { return nil }
        let paths = undamagedPathsToExtract(paths)
        guard !paths.isEmpty else { return nil }
        extract(paths, nextToArchive: false, while: { [weak self] in self?.canExtractUndamaged(tested) == true })
        return paths
    }

    // MARK: - Password

    /// The app's password sheet, showing `error` from the start; a password that opens the archive file tests
    /// it again (`runTest(_:entered:)`). A wrong one keeps the sheet up; another failure shows its alert.
    private func askForTestPassword(_ reader: any ArchiveReading, error: String? = nil) {
        guard let window, let document else { return }
        let url = reader.url
        let nameEncoding = reader.nameEncoding
        let engine = ArchiveDocument.engine
        let service = ArchiveDocument.keychainService
        let holder = TestSheetHolder()
        let sheet = ArchiveTestPasswordSheet(
            name: document.displayName ?? url.lastPathComponent,
            initialError: error,
            attempt: { [weak self] password, remember in
                do {
                    let reopened = try await engine.openWithNameEncoding(url, password, nameEncoding)
                    holder.end()
                    // A zip opens without a password, whatever its encrypted entries use: the Keychain gets it
                    // once the test read with it.
                    let entered = EnteredTestPassword(password: password, remember: remember, keychainService: service)
                    window.whenNoSheetAttached { self?.runTest(reopened, entered: entered) }
                    return nil
                } catch ArchiveError.wrongPassword, ArchiveError.passwordRequired {
                    return Self.wrongPasswordMessage
                } catch {
                    holder.end()
                    self?.present(error)
                    return nil
                }
            },
            cancel: { holder.end() })
        holder.begin(sheet, on: window)
    }
}

/// A password the user entered for Test Archive, and the Keychain service Remember in Keychain keeps it in.
struct EnteredTestPassword {
    let password: String
    let remember: Bool
    var keychainService = ArchiveDocument.keychainService
}

/// One Test Archive sheet (result or password) on the archive window: kept until it ends.
@MainActor
private final class TestSheetHolder {
    private var sheet: NSWindow?

    func begin(_ content: some View, on window: NSWindow) {
        let sheet = NSWindow(contentViewController: NSHostingController(rootView: content))
        sheet.isReleasedWhenClosed = false
        self.sheet = sheet
        window.whenNoSheetAttached { window.beginSheet(sheet) }
    }

    func end() {
        guard let sheet else { return }
        self.sheet = nil
        if let parent = sheet.sheetParent {
            parent.endSheet(sheet)
        } else {
            sheet.orderOut(nil)
        }
    }
}
