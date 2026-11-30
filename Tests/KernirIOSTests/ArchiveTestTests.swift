import Foundation
import Testing
import UIKit
import KernirCore
import os
@testable import Kernir

/// Test Archive's decision once the engine's test ends: nothing (cancelled), the password prompt, the error
/// alert, the clean alert or the result sheet, and the note about unsaved changes.
struct ArchiveTestOutcomeTests {
    static let clean = ArchiveTestReport(checkedCount: 3, failures: [], notChecked: [], coverage: .dataChecksums)
    static let damaged = ArchiveTestReport(
        checkedCount: 2,
        failures: [ArchiveTestFailure(path: "a.txt", error: .corrupted("ZIP bad CRC"), sameBlockPaths: [])],
        notChecked: [], coverage: .dataChecksums)
    static let locked = ArchiveTestReport(
        checkedCount: 2,
        failures: [ArchiveTestFailure(path: "secret.txt", error: .passwordRequired, sameBlockPaths: [])],
        notChecked: [], coverage: .dataChecksums)
    static let wrongPassword = ArchiveTestReport(
        checkedCount: 2,
        failures: [ArchiveTestFailure(path: "secret.txt", error: .wrongPassword, sameBlockPaths: [])],
        notChecked: [], coverage: .dataChecksums)
    static let allWrongPassword = ArchiveTestReport(
        checkedCount: 0,
        failures: [ArchiveTestFailure(path: "a.txt", error: .wrongPassword, sameBlockPaths: []),
                   ArchiveTestFailure(path: "b.txt", error: .wrongPassword, sameBlockPaths: [])],
        notChecked: [], coverage: .dataChecksums)
    private static let wrongPasswordAndDamage = ArchiveTestReport(
        checkedCount: 0,
        failures: [ArchiveTestFailure(path: "a.txt", error: .wrongPassword, sameBlockPaths: []),
                   ArchiveTestFailure(path: "b.txt", error: .corrupted("ZIP bad CRC"), sameBlockPaths: [])],
        notChecked: [], coverage: .dataChecksums)
    private static let truncated = ArchiveTestReport(checkedCount: 1, failures: [], notChecked: ["b.txt"],
                                                     coverage: .headersOnly)

    private func outcome(_ result: Result<ArchiveTestReport, any Error>, isCancelled: Bool = false,
                         hasUnsavedChanges: Bool = false) -> ArchiveTestOutcome {
        ArchiveTestOutcome(result: result, isCancelled: isCancelled, archiveName: "x.zip", format: .zip,
                           hasUnsavedChanges: hasUnsavedChanges, appName: "Lutik")
    }

    @Test func cleanReportIsTheAlert() {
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
        guard case .cancelled = outcome(.failure(CancellationError())),
              case .cancelled = outcome(.failure(ArchiveError.cancelled)),
              case .cancelled = outcome(.success(Self.damaged), isCancelled: true) else {
            Issue.record("expected .cancelled")
            return
        }
    }

    /// A missing password asks for one with no error; a wrong one says so.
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

    /// Some entries read and others failed with a wrong password (zip entries can use different passwords),
    /// or not every failure is a wrong password: the result shows, and the password isn't kept.
    @Test func enteredPasswordIsPartlyRightWithSomeEntriesRead() {
        #expect(ArchiveTestOutcome.enteredPasswordVerdict(.success(Self.wrongPassword), isCancelled: false) == .partly)
        #expect(ArchiveTestOutcome.enteredPasswordVerdict(.success(Self.wrongPasswordAndDamage), isCancelled: false) == .partly)
    }

    /// Cancelled, or another error: nothing tells whether the password is right.
    @Test func enteredPasswordIsUnknownOtherwise() {
        #expect(ArchiveTestOutcome.enteredPasswordVerdict(.success(Self.clean), isCancelled: true) == .unknown)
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
        #expect(note == "Tested the saved file. Unsaved changes aren’t included.")
        #expect(ArchiveTestOutcome.unsavedChangesNote(hasUnsavedChanges: false) == nil)
        guard case .clean(_, let cleanNote) = outcome(.success(Self.clean), hasUnsavedChanges: true),
              case .problems(_, let problemsNote, _) = outcome(.success(Self.damaged), hasUnsavedChanges: true) else {
            Issue.record("expected .clean and .problems")
            return
        }
        #expect(cleanNote == note)
        #expect(problemsNote == note)
    }

    @Test func cleanAlertTextIsCoverageThenNote() {
        let summary = ArchiveTestSummary(report: Self.clean, archiveName: "x.zip", format: .zip, appName: "Lutik")
        #expect(ArchiveTestOutcome.cleanAlertText(summary, note: nil) == summary.coverageLine)
        #expect(ArchiveTestOutcome.cleanAlertText(summary, note: "Note.") == summary.coverageLine + "\n\nNote.")
    }

    /// File > Test Archive on iPad: no key, as on the Mac, performed by the navigation controller.
    @MainActor @Test func fileMenuHasTestArchive() {
        let command = ArchiveCommands.testArchive
        #expect(command.title == "Test Archive")
        #expect(command.action == #selector(ArchiveNavigationController.testArchive(_:)))
        #expect(!ArchiveCommands.all.contains { $0.action == command.action })
    }
}

/// The title menu's Test Archive: after the menu UIKit gave the level, wrapped only once however often the
/// navigation item updates.
@MainActor struct ArchiveTitleMenuTests {
    /// Titles of a menu's actions, sections flattened.
    static func titles(_ menu: UIMenu?) -> [String] {
        (menu?.children ?? []).flatMap { element -> [String] in
            if let sub = element as? UIMenu { return titles(sub) }
            return [element.title]
        }
    }

    @Test func keepsUIKitsItemsAndWrapsOnce() {
        let item = UINavigationItem(title: "x.zip")
        var baseCalls = 0
        item.titleMenuProvider = { suggested in
            baseCalls += 1
            return UIMenu(title: "x.zip", children: suggested + [UIAction(title: "Rename") { _ in }])
        }
        ArchiveTitleMenu.install(on: item) { nil }
        ArchiveTitleMenu.install(on: item) { nil }
        ArchiveTitleMenu.install(on: item) { nil }
        #expect(baseCalls == 1)
        let menu = item.titleMenuProvider?([UIAction(title: "Duplicate") { _ in }])
        #expect(baseCalls == 2)
        #expect(menu?.title == "x.zip")
        #expect(Self.titles(menu) == ["Duplicate", "Rename"])
    }

    @Test func withoutAProviderKeepsTheSuggestedItems() {
        let item = UINavigationItem(title: "x.zip")
        ArchiveTitleMenu.install(on: item) { nil }
        ArchiveTitleMenu.install(on: item) { nil }
        let menu = item.titleMenuProvider?([UIAction(title: "Move") { _ in }])
        #expect(Self.titles(menu) == ["Move"])
    }

    /// UIKit setting a provider of its own again on a later update: that one is wrapped in turn.
    @Test func wrapsANewProviderAgain() {
        let item = UINavigationItem(title: "x.zip")
        ArchiveTitleMenu.install(on: item) { nil }
        item.titleMenuProvider = { UIMenu(children: $0 + [UIAction(title: "Export") { _ in }]) }
        ArchiveTitleMenu.install(on: item) { nil }
        #expect(item.titleMenuProvider?([ArchiveTitleMenu.probe])?.identifier == ArchiveTitleMenu.marker)
        #expect(Self.titles(item.titleMenuProvider?([])) == ["Export"])
    }
}

/// The title menu on screen: the document's root, with UIKit's own items, and a pushed folder level, each with
/// Test Archive once however often UIKit updates the navigation item.
@MainActor @Suite struct ArchiveTitleMenuHostedTests {
    /// Returns once `nav`'s push or pop under way has finished (at once without one).
    private func transitionEnded(in nav: UINavigationController) async {
        guard let coordinator = nav.transitionCoordinator else { return nav.view.layoutIfNeeded() }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            coordinator.animate(alongsideTransition: nil) { _ in continuation.resume() }
        }
    }

    @available(iOS 18.0, *)
    @Test(.timeLimit(.minutes(1))) func rootAndPushedLevelHaveTestArchiveOnce() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let nav = ArchiveDocumentViewController.makeLaunchNavigation(session: nil, look: .art)
        let docVC = try #require(nav.viewControllers.first as? ArchiveDocumentViewController)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = nav
        window.isHidden = false
        let document = ArchiveDocument(fileURL: try Fixture.copy("zip/deflate.zip"))
        #expect(await document.openOnMain())
        let (installed, content) = AsyncStream<ScreenState>.makeStream()
        docVC.screenStateDidChange = { if let state = $0 { content.yield(state) } }
        docVC.document = document
        var opened: ScreenState?
        for await state in installed { opened = state; break }
        docVC.screenStateDidChange = nil
        let state = try #require(opened)
        #expect(docVC.screenState === state)
        docVC.navigationItemDidUpdate()
        docVC.navigationItemDidUpdate()
        let suggested = UIAction(title: "Duplicate") { _ in }
        let root = ArchiveTitleMenuTests.titles(docVC.navigationItem.titleMenuProvider?([suggested]))
        #expect(root.contains("Duplicate"))
        #expect(root.last == "Test Archive")
        #expect(root.filter { $0 == "Test Archive" }.count == 1)

        state.openFolder?("docs")
        await transitionEnded(in: nav)
        let level = try #require(nav.topViewController as? FolderHostingController)
        #expect(level.viewIfLoaded?.window != nil)
        level.view.layoutIfNeeded()
        // Once more: a later SwiftUI toolbar replacement of either level's items is seen too.
        docVC.navigationItemDidUpdate()
        await Task.yield()
        level.view.layoutIfNeeded()
        #expect(ArchiveTitleMenuTests.titles(level.navigationItem.titleMenuProvider?([])) == ["Test Archive"])

        docVC.document = nil
        // The controller closes the document it let go of; a second close would never call back.
        await document.closedByController()
        window.isHidden = true
        window.rootViewController = nil
    }
}

/// A reader whose test returns or throws what each call to `tests` gives, in turn.
private struct TestedReader: ArchiveReading {
    let base: FakeReader
    let tests: @Sendable () async throws -> ArchiveTestReport

    var url: URL { base.url }
    var volumeURLs: [URL] { base.volumeURLs }
    var format: ArchiveFormat { base.format }
    var entries: [ArchiveEntry] { base.entries }
    var isEncrypted: Bool { base.isEncrypted }
    var encryption: ArchiveEncryption { base.encryption }
    var compressionMethod: ArchiveCompressionMethod? { base.compressionMethod }
    var nameEncoding: ArchiveNameEncoding { base.nameEncoding }
    var legacyNameEncoding: String.Encoding? { base.legacyNameEncoding }
    var comment: ArchiveComment? { base.comment }

    func extract(_ paths: [String]?, to directory: URL, progress: ArchiveProgressHandler?) async throws {
        try await base.extract(paths, to: directory, progress: progress)
    }

    func extractToTemporaryFile(_ path: String) async throws -> URL {
        try await base.extractToTemporaryFile(path)
    }

    func test(progress: ArchiveProgressHandler?) async throws -> ArchiveTestReport {
        try await tests()
    }
}

/// Test Archive on a document: the clean alert, the result sheet with Copy Report, the error alert, and the
/// password prompt that tests again. In `ScreenStateTests` for its `.serialized`: `ArchiveDocument.engine` is
/// a process-wide test seam.
extension ScreenStateTests {
    /// Opens a copy of a ZIP fixture whose readers' tests answer `tests`; `passwords` records each open's.
    /// The document remembers passwords under a Keychain service of its own (`removeRememberedPassword`).
    /// `opening` runs in each open before it returns.
    private func openTested(_ tests: @escaping @Sendable (String?) async throws -> ArchiveTestReport,
                            passwords: PasswordLog = .init(),
                            opening: @escaping @Sendable (String?) async -> Void = { _ in }) async throws -> ScreenState {
        let url = try Fixture.copy("zip/deflate.zip")
        ArchiveDocument.engine = DocumentEngine(
            open: { url, password in
                passwords.append(password)
                await opening(password)
                return TestedReader(base: FakeReader.sample(url: url), tests: { try await tests(password) })
            },
            write: { _, _, _, _, _, _ in throw ArchiveError.notImplemented })
        defer { ArchiveDocument.engine = .live }
        let document = ArchiveDocument(fileURL: url, keychainService: "com.kernir.app.tests.\(UUID().uuidString)")
        #expect(await document.openOnMain())
        #expect(document.session.model != nil)
        return ScreenState(document: document)
    }

    @Test func testArchiveCleanShowsTheAlert() async throws {
        let state = try await openTested { _ in ArchiveTestOutcomeTests.clean }
        #expect(state.canTestArchive)
        await state.testArchive()
        #expect(state.progress == nil)
        #expect(state.archiveTest.sheet == nil)
        let summary = ArchiveTestSummary(report: ArchiveTestOutcomeTests.clean, archiveName: state.name,
                                         format: .zip)
        #expect(state.alert?.title == summary.title)
        #expect(state.alert?.message == summary.coverageLine)
    }

    @Test func testArchiveDamageShowsTheSheetAndCopiesTheReport() async throws {
        let state = try await openTested { _ in ArchiveTestOutcomeTests.damaged }
        await state.testArchive()
        #expect(state.alert == nil)
        guard let sheet = state.archiveTest.sheet, case .result(let summary, let note, let offersPassword) = sheet.content else {
            Issue.record("expected the result sheet")
            return
        }
        #expect(note == nil)
        #expect(!offersPassword)
        #expect(state.canShowTestSheet)
        #expect(!state.canTestArchive)

        let pasteboard = UIPasteboard.withUniqueName()
        ScreenState.pasteboard = pasteboard
        defer {
            ScreenState.pasteboard = .general
            UIPasteboard.remove(withName: pasteboard.name)
        }
        state.copyTestReport(summary)
        #expect(pasteboard.string == summary.reportText)

        state.closeTestSheet()
        state.testSheetDidDismiss()
        #expect(state.archiveTest.sheet == nil)
        #expect(state.canTestArchive)
    }

    @Test func testArchiveFailureShowsTheErrorAlert() async throws {
        let state = try await openTested { _ in throw ArchiveError.notImplemented }
        await state.testArchive()
        #expect(state.archiveTest.sheet == nil)
        #expect(state.alert?.title == "Couldn't test “\(state.name)”")
    }

    /// Test Archive last in the title menu of the root and of a pushed level, once, enabled while a test can start.
    @Test func titleMenuHasTestArchiveOnEveryLevel() async throws {
        let state = try await openTested { _ in ArchiveTestOutcomeTests.clean }
        let root = UINavigationItem(title: state.name)
        root.titleMenuProvider = { UIMenu(children: $0 + [UIAction(title: "Rename") { _ in }]) }
        ArchiveTitleMenu.install(on: root) { state }
        ArchiveTitleMenu.install(on: root) { state }
        let menu = root.titleMenuProvider?([])
        #expect(ArchiveTitleMenuTests.titles(menu) == ["Rename", "Test Archive"])
        let test = (menu?.children.last as? UIMenu)?.children.first as? UIAction
        #expect(test?.attributes.contains(.disabled) == false)

        let level = FolderHostingController(state: state, path: "dir")
        #expect(ArchiveTitleMenuTests.titles(level.navigationItem.titleMenuProvider?([])) == ["Test Archive"])

        state.archiveTest.sheet = ArchiveTestSheet(content: .password, reader: try #require(state.model?.reader))
        let busy = (root.titleMenuProvider?([])?.children.last as? UIMenu)?.children.first as? UIAction
        #expect(busy?.attributes.contains(.disabled) == true)
    }

    /// The password `state`'s document remembers in its own Keychain service.
    private func rememberedPassword(_ state: ScreenState) -> String? {
        KeychainPasswordStore.password(for: state.document.fileURL, service: state.document.keychainService)
    }

    private func removeRememberedPassword(_ state: ScreenState) {
        KeychainPasswordStore.remove(for: state.document.fileURL, service: state.document.keychainService)
    }

    /// Up to the password prompt from a result sheet offering one.
    private func askForPassword(_ state: ScreenState) throws {
        guard case .result(_, _, true)? = state.archiveTest.sheet?.content else {
            Issue.record("expected the result sheet offering a password")
            return
        }
        state.askForTestPassword(try #require(state.archiveTest.sheet?.reader))
        guard case .password? = state.archiveTest.sheet?.content else {
            Issue.record("expected the password prompt")
            return
        }
        #expect(state.archiveTest.passwordError == nil)
    }

    /// A password the test needs: the prompt; a password that opens the file closes it, and once it has gone
    /// the test runs again with the reader that password opened. Remember in Keychain keeps it only once that
    /// test has read with it.
    @Test func testArchivePasswordTestsAgain() async throws {
        let passwords = PasswordLog()
        let state = try await openTested({ password in
            password == "secret" ? ArchiveTestOutcomeTests.clean : ArchiveTestOutcomeTests.locked
        }, passwords: passwords)
        defer { removeRememberedPassword(state) }
        await state.testArchive()
        try askForPassword(state)
        await state.testWithPassword("secret", remember: true)
        #expect(state.archiveTest.sheet == nil)
        #expect(state.archiveTest.pendingReader != nil)
        #expect(passwords.values.last == "secret")
        #expect(rememberedPassword(state) == nil)

        state.testSheetDidDismiss()
        #expect(state.archiveTest.pendingReader == nil)
        await state.archiveTest.task?.value
        let summary = ArchiveTestSummary(report: ArchiveTestOutcomeTests.clean, archiveName: state.name,
                                         format: .zip)
        #expect(state.alert?.title == summary.title)
        #expect(rememberedPassword(state) == "secret")
    }

    /// A zip opens with any password; its test tells a wrong one: nothing read, every entry a wrong password.
    /// The prompt again, saying so, and the Keychain doesn't keep it.
    @Test func testArchiveWrongEnteredPasswordAsksAgain() async throws {
        let state = try await openTested { password in
            password == nil ? ArchiveTestOutcomeTests.locked : ArchiveTestOutcomeTests.allWrongPassword
        }
        defer { removeRememberedPassword(state) }
        await state.testArchive()
        try askForPassword(state)
        await state.testWithPassword("nope", remember: true)
        state.testSheetDidDismiss()
        await state.archiveTest.task?.value
        guard case .password? = state.archiveTest.sheet?.content else {
            Issue.record("expected the password prompt again")
            return
        }
        #expect(state.archiveTest.passwordError == ArchiveError.wrongPassword.localizedDescription)
        #expect(state.alert == nil)
        #expect(rememberedPassword(state) == nil)
    }

    /// Some entries read with the password and others didn't (zip entries can use different passwords): the
    /// result shows, offering another password, and the Keychain doesn't keep this one.
    @Test func testArchivePartlyRightPasswordShowsTheResult() async throws {
        let state = try await openTested { password in
            password == nil ? ArchiveTestOutcomeTests.locked : ArchiveTestOutcomeTests.wrongPassword
        }
        defer { removeRememberedPassword(state) }
        await state.testArchive()
        try askForPassword(state)
        await state.testWithPassword("half", remember: true)
        state.testSheetDidDismiss()
        await state.archiveTest.task?.value
        guard case .result(_, _, true)? = state.archiveTest.sheet?.content else {
            Issue.record("expected the result sheet offering a password")
            return
        }
        #expect(rememberedPassword(state) == nil)
    }

    /// A test that couldn't read anything for a wrong password asks for one, saying the password is wrong; a
    /// missing one asks without an error.
    @Test func testArchiveWrongPasswordPromptShowsTheError() async throws {
        let wrong = try await openTested { _ in throw ArchiveError.wrongPassword }
        await wrong.testArchive()
        guard case .password? = wrong.archiveTest.sheet?.content else {
            Issue.record("expected the password prompt")
            return
        }
        #expect(wrong.archiveTest.passwordError == ArchiveError.wrongPassword.localizedDescription)

        let missing = try await openTested { _ in throw ArchiveError.passwordRequired }
        await missing.testArchive()
        guard case .password? = missing.archiveTest.sheet?.content else {
            Issue.record("expected the password prompt")
            return
        }
        #expect(missing.archiveTest.passwordError == nil)
    }

    /// Opens a document whose test signals `started` and then waits until cancelled; a test that isn't
    /// cancelled ends with damage after 20 seconds, and its result sheet fails the caller.
    private func openWaitingTest() async throws -> (ScreenState, started: AsyncStream<Void>) {
        let (started, signal) = AsyncStream<Void>.makeStream()
        let state = try await openTested { _ in
            signal.yield()
            try await Task.sleep(for: .seconds(20))
            return ArchiveTestOutcomeTests.damaged
        }
        return (state, started)
    }

    /// A save starting while the test reads (Save, ⌘S, or the window going to the background,
    /// `saveForBackground`) may replace the file: it cancels the test, which ends quietly.
    @Test(.timeLimit(.minutes(1))) func saveCancelsTheTest() async throws {
        let (state, started) = try await openWaitingTest()
        let running = Task { await state.testArchive() }
        for await _ in started { break }
        state.session.saveFraction = 0
        await running.value
        state.session.saveFraction = nil
        #expect(state.archiveTest.sheet == nil)
        #expect(state.alert == nil)
        #expect(state.progress == nil)
    }

    /// A save starting while the result sheet is up: the sheet goes, as it describes the file before the save.
    /// The password prompt stays, and other cancels (the document going) leave the result sheet alone.
    @Test func saveTakesTheResultSheetAway() async throws {
        let state = try await openTested { _ in ArchiveTestOutcomeTests.damaged }
        await state.testArchive()
        guard case .result? = state.archiveTest.sheet?.content else {
            Issue.record("expected the result sheet")
            return
        }
        state.cancelArchiveTest()
        #expect(state.archiveTest.sheet != nil)
        state.session.saveFraction = 0
        state.session.saveFraction = nil
        #expect(state.archiveTest.sheet == nil)

        let reader = try #require(state.model?.reader)
        state.askForTestPassword(reader)
        state.session.saveFraction = 0
        state.session.saveFraction = nil
        guard case .password? = state.archiveTest.sheet?.content else {
            Issue.record("expected the password prompt to stay")
            return
        }
    }

    /// The window going (`SceneDelegate.sceneDidDisconnect`) closes its document without its content going
    /// (`removeContent`): the test still ends, quietly.
    @Test(.timeLimit(.minutes(1))) func windowGoingCancelsTheTest() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let (state, started) = try await openWaitingTest()
        let controller = ArchiveDocumentViewController(document: nil)
        controller.screenState = state
        let delegate = SceneDelegate()
        delegate.documentVC = controller
        let running = Task { await state.testArchive() }
        for await _ in started { break }
        delegate.sceneDidDisconnect(scene)
        await running.value
        #expect(state.archiveTest.sheet == nil)
        #expect(state.alert == nil)
        #expect(state.archiveTest.task == nil)
    }

    /// The document going (`ArchiveDocumentViewController.removeContent`) cancels the test, and a password
    /// that opened the archive no longer tests it.
    @Test(.timeLimit(.minutes(1))) func cancelArchiveTestStopsTheTestAndThePendingOne() async throws {
        let (state, started) = try await openWaitingTest()
        let running = Task { await state.testArchive() }
        for await _ in started { break }
        state.cancelArchiveTest()
        await running.value
        #expect(state.archiveTest.sheet == nil)
        #expect(state.alert == nil)

        let reader = try #require(state.model?.reader)
        state.askForTestPassword(reader)
        state.archiveTest.pendingReader = reader
        state.archiveTest.sheet = nil
        let task = state.archiveTest.task
        state.cancelArchiveTest()
        #expect(state.archiveTest.pendingReader == nil)
        state.testSheetDidDismiss()
        #expect(state.archiveTest.task == task)
    }

    /// A save starting, or the document going, while the progress sheet stays up its minimum time after the
    /// read ended: the test still ends quietly.
    @Test(.timeLimit(.minutes(1))) func cancelAfterTheReadEndedIsQuiet() async throws {
        let (ended, signal) = AsyncStream<Void>.makeStream()
        let state = try await openTested { _ in
            defer { signal.yield() }
            return ArchiveTestOutcomeTests.damaged
        }
        let running = Task { await state.testArchive() }
        for await _ in ended { break }
        // The read has returned; the sheet stays up for `minimumSheetTime` (700 ms) after it came up.
        try await Task.sleep(for: .milliseconds(150))
        #expect(state.progress != nil)
        state.cancelArchiveTest()
        await running.value
        #expect(state.archiveTest.sheet == nil)
        #expect(state.alert == nil)
    }

    /// The document going, or a save starting, while the typed password opens the archive: that password
    /// doesn't test it once the prompt has gone, nor go to the Keychain.
    @Test(.timeLimit(.minutes(1))) func cancelDuringThePasswordOpenDropsThePassword() async throws {
        let (opening, signal) = AsyncStream<Void>.makeStream()
        let (release, go) = AsyncStream<Void>.makeStream()
        let state = try await openTested({ password in
            password == "secret" ? ArchiveTestOutcomeTests.clean : ArchiveTestOutcomeTests.locked
        }, opening: { password in
            guard password == "secret" else { return }
            signal.yield()
            for await _ in release { break }
        })
        defer { removeRememberedPassword(state) }
        await state.testArchive()
        try askForPassword(state)
        let typed = Task { await state.testWithPassword("secret", remember: true) }
        for await _ in opening { break }
        state.cancelArchiveTest()
        go.yield()
        await typed.value
        #expect(state.archiveTest.pendingReader == nil)
        #expect(state.archiveTest.pendingPassword == nil)
        state.closeTestSheet()
        state.testSheetDidDismiss()
        #expect(state.archiveTest.task == nil)
        #expect(rememberedPassword(state) == nil)
    }

    /// Two taps on Test Archive before the first test's progress sheet is up start one test.
    @Test func oneTestAtATime() async throws {
        let tested = PasswordLog()
        let state = try await openTested { password in
            tested.append(password)
            return ArchiveTestOutcomeTests.clean
        }
        let first = Task { await state.testArchive() }
        let second = Task { await state.testArchive() }
        await first.value
        await second.value
        #expect(tested.values.count == 1)
        #expect(state.archiveTest.task == nil)
    }

    /// The password prompt went while a save started: the test doesn't run over it, and the password that
    /// opened the archive is dropped.
    @Test func testSheetDidDismissWhileBusyDoesNotTest() async throws {
        let passwords = PasswordLog()
        let state = try await openTested({ password in
            password == "secret" ? ArchiveTestOutcomeTests.clean : ArchiveTestOutcomeTests.locked
        }, passwords: passwords)
        defer { removeRememberedPassword(state) }
        await state.testArchive()
        try askForPassword(state)
        await state.testWithPassword("secret", remember: true)
        let task = state.archiveTest.task
        state.session.saveFraction = 0
        state.testSheetDidDismiss()
        state.session.saveFraction = nil
        #expect(state.archiveTest.pendingReader == nil)
        #expect(state.archiveTest.task == task)
        #expect(state.alert == nil)
        #expect(rememberedPassword(state) == nil)
    }
}

/// The passwords opens were asked with, from any thread.
final class PasswordLog: Sendable {
    private let lock = OSAllocatedUnfairLock<[String?]>(initialState: [])
    func append(_ password: String?) { lock.withLock { $0.append(password) } }
    var values: [String?] { lock.withLock { $0 } }
}
