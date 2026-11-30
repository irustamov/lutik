import Foundation
import Observation
import os
import Testing
import KernirCore
@testable import Kernir

/// "Test before replacing the original" on iOS (ScreenState+TestBeforeReplace.swift): Save over the original
/// asks or tests first as the setting says; damage keeps the original and shows the result. Each test keeps
/// the setting in a defaults suite of its own (`makeTestDefaults`).
extension ScreenStateTests {
    /// A document whose readers' tests answer `tests` and whose writes are counted, with its own defaults.
    @MainActor private struct Saving {
        let state: ScreenState
        let document: ArchiveDocument
        let writes: OSAllocatedUnfairLock<Int>
        let testRuns: OSAllocatedUnfairLock<Int>
        let defaults: UserDefaults
        let suite: String

        var settings: TestBeforeReplaceSettings { TestBeforeReplaceSettings(defaults: defaults) }

        func close() async {
            await document.closeOnMain()
            removeTestDefaults(defaults, suite: suite)
        }
    }

    /// Opens a copy of `zip/deflate.zip` with `policy` set (nil: unset, Ask) and removes README.md, so a
    /// Save would write over the original. `empty`: the original lists nothing (a new archive, made empty
    /// by New Archive, or an empty one), and a file is added instead. `beforeWrite`: awaited at the start of
    /// each write (an `OpenGate` holds the save there).
    private func openEdited(_ policy: TestBeforeReplacePolicy?, empty: Bool = false,
                            beforeWrite: @escaping @Sendable () async -> Void = {},
                            tests: @escaping @Sendable () async throws -> ArchiveTestReport) async throws -> Saving {
        let url = try Fixture.copy("zip/deflate.zip")
        let writes = OSAllocatedUnfairLock(initialState: 0)
        let testRuns = OSAllocatedUnfairLock(initialState: 0)
        let document: ArchiveDocument
        do {
            ArchiveDocument.engine = DocumentEngine(
                open: { url, _ in
                    SaveTestedReader(base: empty ? FakeReader(entries: [], url: url) : FakeReader.sample(url: url),
                                     tests: {
                        testRuns.withLock { $0 += 1 }
                        return try await tests()
                    })
                },
                write: { _, _, _, url, _, _ in
                    await beforeWrite()
                    writes.withLock { $0 += 1 }
                    try Data("fake archive".utf8).write(to: url)
                })
            defer { ArchiveDocument.engine = .live }
            document = ArchiveDocument(fileURL: url, keychainService: "com.kernir.app.tests.\(UUID().uuidString)")
            #expect(await document.openOnMain())
        }
        let (defaults, suite) = makeTestDefaults("KernirIOSTests.TestBeforeReplace")
        if let policy { TestBeforeReplaceSettings(defaults: defaults).policy = policy }
        let state = ScreenState(document: document)
        state.testBeforeReplaceDefaults = defaults
        let model = try #require(state.model)
        if empty {
            let added = url.deletingLastPathComponent().appendingPathComponent("added-\(UUID().uuidString).txt")
            try Data("added".utf8).write(to: added)
            model.add([added], to: "")
        } else {
            model.remove(["README.md"])
        }
        try await waitUntil { document.hasUnsavedChanges }
        return Saving(state: state, document: document, writes: writes, testRuns: testRuns,
                      defaults: defaults, suite: suite)
    }

    @Test func damagedOriginalIsNotReplacedAndShowsTheDamage() async throws {
        let test = try await openEdited(.alwaysTest) { ArchiveTestOutcomeTests.damaged }
        await test.state.save()
        #expect(test.testRuns.withLock { $0 } == 1)
        #expect(test.writes.withLock { $0 } == 0)
        #expect(test.document.hasUnsavedChanges)
        #expect(test.state.hasChanges)
        guard case .result(_, let note, _)? = test.state.archiveTest.sheet?.content else {
            Issue.record("expected the damage list, got \(String(describing: test.state.archiveTest.sheet?.content))")
            return await test.close()
        }
        // Not Test Archive's "Tested the saved file…": the save was refused.
        #expect(note == TestBeforeReplaceSettings.notSavedUseSaveACopyNote)
        #expect(test.state.archiveTest.sheet?.undamaged == .unavailable)
        await test.close()
    }

    /// Test Archive with edits still says what it tested, not that a save was refused.
    @Test func testArchiveWithEditsKeepsTheUnsavedChangesNote() async throws {
        let test = try await openEdited(.alwaysTest) { ArchiveTestOutcomeTests.damaged }
        await test.state.testArchive()
        #expect(test.writes.withLock { $0 } == 0)
        guard case .result(_, let note, _)? = test.state.archiveTest.sheet?.content else {
            Issue.record("expected the damage list")
            return await test.close()
        }
        #expect(note == ArchiveTestOutcome.unsavedChangesNote(hasUnsavedChanges: true))
        await test.close()
    }

    /// Items never reached and no failure (a truncated original): the save is refused as for damage.
    @Test func notCheckedOnlyOriginalIsNotReplaced() async throws {
        let truncated = ArchiveTestReport(checkedCount: 1, failures: [], notChecked: ["README.md"],
                                          coverage: .headersOnly)
        let test = try await openEdited(.alwaysTest) { truncated }
        await test.state.save()
        #expect(test.writes.withLock { $0 } == 0)
        #expect(test.document.hasUnsavedChanges)
        guard case .result(_, let note, _)? = test.state.archiveTest.sheet?.content else {
            Issue.record("expected the problems sheet")
            return await test.close()
        }
        #expect(note == TestBeforeReplaceSettings.notSavedUseSaveACopyNote)
        await test.close()
    }

    /// An original the test can't read at all: "Couldn't test", saying nothing was saved.
    @Test func unreadableOriginalSaysNotSaved() async throws {
        let test = try await openEdited(.alwaysTest) { throw ArchiveError.corrupted("unreadable") }
        await test.state.save()
        #expect(test.writes.withLock { $0 } == 0)
        #expect(test.document.hasUnsavedChanges)
        #expect(test.state.archiveTest.sheet == nil)
        #expect(test.state.alert?.title == test.state.couldNotTestTitle)
        #expect(test.state.alert?.message.contains(TestBeforeReplaceSettings.notSavedLine) == true)
        await test.close()
    }

    /// A second Save while Save's test runs (a double tap) does nothing: no untested write, no cancelled test.
    /// The first save goes on once the test reads. Save is disabled meanwhile.
    @Test(.timeLimit(.minutes(1))) func secondSaveDuringTheTestDoesNothing() async throws {
        let gate = OpenGate()
        let test = try await openEdited(.alwaysTest) {
            await gate.pass()
            return ArchiveTestOutcomeTests.clean
        }
        let state = test.state
        #expect(state.isSaveEnabled)
        let first = Task { await state.save() }
        try await waitUntil { gate.arrivals == 1 }
        #expect(state.isTestingBeforeSave)
        #expect(!state.isSaveEnabled)
        #expect(!state.canSaveNow)
        let running = state.archiveTest.task
        await state.save()
        #expect(running?.isCancelled == false)
        #expect(test.writes.withLock { $0 } == 0)
        #expect(test.testRuns.withLock { $0 } == 1)
        gate.open()
        await first.value
        #expect(test.writes.withLock { $0 } == 1)
        #expect(!state.isTestingBeforeSave)
        #expect(state.alert == nil)
        try await waitUntil { !test.document.hasUnsavedChanges }
        await test.close()
    }

    /// From a clean test's end until its save is writing (`isSaving`, set a few main-queue turns later by
    /// UIDocument's save), Save stays disabled and a second Save (⌘S again) does nothing: no second test, no
    /// stale "Test “x” before replacing it?" (Ask), one write. `asked`: Ask, answered Test and Save.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func saveStaysDisabledFromTheCleanTestToTheWrite(asked: Bool) async throws {
        let gate = OpenGate()
        let test = try await openEdited(asked ? nil : .alwaysTest) {
            await gate.pass()
            return ArchiveTestOutcomeTests.clean
        }
        let state = test.state
        if asked {
            await state.save()
            #expect(state.testBeforeReplaceQuestion)
        }
        let first = asked
            ? Task { await state.answerTestBeforeReplaceQuestion(.test) }
            : Task { await state.save() }
        try await waitUntil { gate.arrivals == 1 }
        #expect(state.isTestingBeforeSave)
        // The first main-queue turn after the test ends, ahead of the save's own start (`saveFraction`).
        let seenEnabled = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        let second = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
        withObservationTracking {
            _ = state.isTestingBeforeSave
        } onChange: {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let enabled = state.isSaveEnabled
                    seenEnabled.withLock { $0 = enabled }
                    let task = Task { await state.save() }
                    second.withLock { $0 = task }
                }
            }
        }
        gate.open()
        await first.value
        try await waitUntil { second.withLock { $0 } != nil }
        await second.withLock { $0 }?.value
        #expect(seenEnabled.withLock { $0 } == false)
        #expect(test.testRuns.withLock { $0 } == 1)
        #expect(test.writes.withLock { $0 } == 1)
        #expect(!state.testBeforeReplaceQuestion)
        #expect(state.alert == nil)
        try await waitUntil { !test.document.hasUnsavedChanges && !state.isSaving }
        #expect(state.isSaveEnabled, "nothing pending once the save ended")
        await test.close()
    }

    /// Save itself, not only its disabled button, does nothing while Test Archive runs: no write (Never Test
    /// would write at once), the test not cancelled.
    @Test(.timeLimit(.minutes(1))) func saveDuringTestArchiveDoesNothing() async throws {
        let gate = OpenGate()
        let test = try await openEdited(.neverTest) {
            await gate.pass()
            return ArchiveTestOutcomeTests.clean
        }
        let state = test.state
        let testing = Task { await state.testArchive() }
        try await waitUntil { gate.arrivals == 1 }
        let running = try #require(state.archiveTest.task)
        #expect(!state.isSaveEnabled)
        await state.save()
        #expect(!running.isCancelled)
        #expect(test.writes.withLock { $0 } == 0)
        gate.open()
        await testing.value
        #expect(test.writes.withLock { $0 } == 0)
        #expect(test.document.hasUnsavedChanges)
        await test.close()
    }

    /// Ask, Test and Save, then a second Save while the test runs: no question again, and one save.
    @Test(.timeLimit(.minutes(1))) func secondSaveDuringTheAnsweredTestDoesNothing() async throws {
        let gate = OpenGate()
        let test = try await openEdited(nil) {
            await gate.pass()
            return ArchiveTestOutcomeTests.clean
        }
        let state = test.state
        await state.save()
        #expect(!state.isSaveEnabled)
        let answering = Task { await state.answerTestBeforeReplaceQuestion(.test) }
        try await waitUntil { gate.arrivals == 1 }
        await state.save()
        #expect(!state.testBeforeReplaceQuestion)
        #expect(test.writes.withLock { $0 } == 0)
        gate.open()
        await answering.value
        #expect(test.testRuns.withLock { $0 } == 1)
        #expect(test.writes.withLock { $0 } == 1)
        #expect(!state.testBeforeReplaceQuestion)
        await test.close()
    }

    /// Test and Save answered while another operation runs: refused with the busy message, nothing written.
    /// (Save with Always Test while busy still saves untested, as on the Mac.)
    @Test(.timeLimit(.minutes(1))) func answeredTestAndSaveWhileBusyIsRefused() async throws {
        let test = try await openEdited(nil) { ArchiveTestOutcomeTests.clean }
        let state = test.state
        await state.save()
        #expect(state.testBeforeReplaceQuestion)
        let gate = OpenGate()
        let operation = Task { _ = try? await state.perform("Busy") { _ in await gate.pass() } }
        try await waitUntil { gate.arrivals == 1 }
        #expect(state.runningOperations > 0)
        await state.answerTestBeforeReplaceQuestion(.test)
        #expect(test.testRuns.withLock { $0 } == 0)
        #expect(test.writes.withLock { $0 } == 0)
        #expect(test.document.hasUnsavedChanges)
        #expect(state.alert?.title == state.couldNotTestTitle)
        #expect(state.alert?.message.contains(state.otherTaskMessage) == true)
        #expect(state.alert?.message.contains(TestBeforeReplaceSettings.notSavedLine) == true)
        gate.open()
        await operation.value
        await test.close()
    }

    /// The window going to the background during Save's test: UIKit's save can't wait for it. The test is
    /// cancelled, the edits are written untested, and the waiting Save writes nothing and shows nothing.
    @Test(.timeLimit(.minutes(1))) func backgroundSaveDuringTheTestWritesUntested() async throws {
        let gate = OpenGate()
        let test = try await openEdited(.alwaysTest) {
            await gate.pass()
            return ArchiveTestOutcomeTests.damaged
        }
        let state = test.state
        let first = Task { await state.save() }
        try await waitUntil { gate.arrivals == 1 }
        let running = state.archiveTest.task
        test.document.saveForBackground()
        try await waitUntil { test.writes.withLock { $0 } == 1 }
        #expect(running?.isCancelled == true)
        gate.open()
        await first.value
        #expect(test.writes.withLock { $0 } == 1)
        #expect(!state.isTestingBeforeSave)
        #expect(state.archiveTest.sheet == nil)
        #expect(state.alert == nil)
        try await waitUntil { !test.document.hasUnsavedChanges && !state.isSaving }
        #expect(!test.document.hasUnsavedChanges)
        await test.close()
    }

    /// A clean test saves, once; the save starting (`saveDidStart`) finds no test of its own to cancel.
    @Test func cleanOriginalSavesOnce() async throws {
        let test = try await openEdited(.alwaysTest) { ArchiveTestOutcomeTests.clean }
        await test.state.save()
        #expect(test.testRuns.withLock { $0 } == 1)
        #expect(test.writes.withLock { $0 } == 1)
        #expect(test.state.archiveTest.task == nil)
        #expect(test.state.archiveTest.sheet == nil)
        #expect(test.state.alert == nil)
        try await waitUntil { !test.document.hasUnsavedChanges }
        await test.close()
    }

    /// Cancel during the test (a save starting, the window going: `cancelArchiveTest`): no save, nothing shown.
    @Test(.timeLimit(.minutes(1))) func cancelDuringTheTestSavesNothing() async throws {
        let gate = OpenGate()
        let test = try await openEdited(.alwaysTest) {
            await gate.pass()
            return ArchiveTestOutcomeTests.clean
        }
        let state = test.state
        let save = Task { await state.save() }
        try await waitUntil { gate.arrivals == 1 }
        state.cancelArchiveTest()
        gate.open()
        await save.value
        #expect(test.writes.withLock { $0 } == 0)
        #expect(test.document.hasUnsavedChanges)
        #expect(state.archiveTest.sheet == nil)
        #expect(state.alert == nil)
        await test.close()
    }

    /// Ask: the question goes up and nothing is written until the answer.
    @Test func askAlwaysTestStoresThePolicyThenTestsAndSaves() async throws {
        let test = try await openEdited(nil) { ArchiveTestOutcomeTests.clean }
        await test.state.save()
        #expect(test.state.testBeforeReplaceQuestion)
        #expect(test.writes.withLock { $0 } == 0)
        #expect(test.testRuns.withLock { $0 } == 0)

        await test.state.answerTestBeforeReplaceQuestion(.alwaysTest)
        #expect(!test.state.testBeforeReplaceQuestion)
        #expect(test.settings.policy == .alwaysTest)
        #expect(test.testRuns.withLock { $0 } == 1)
        #expect(test.writes.withLock { $0 } == 1)
        await test.close()
    }

    @Test func askSaveWithoutTestingSavesAndStoresNothing() async throws {
        let test = try await openEdited(nil) { ArchiveTestOutcomeTests.damaged }
        await test.state.save()
        await test.state.answerTestBeforeReplaceQuestion(.saveWithoutTesting)
        #expect(test.testRuns.withLock { $0 } == 0)
        #expect(test.writes.withLock { $0 } == 1)
        #expect(test.defaults.string(forKey: TestBeforeReplaceSettings.key) == nil)
        await test.close()
    }

    @Test func askTestAndSaveOnDamageKeepsTheOriginal() async throws {
        let test = try await openEdited(nil) { ArchiveTestOutcomeTests.damaged }
        await test.state.save()
        await test.state.answerTestBeforeReplaceQuestion(.test)
        #expect(test.testRuns.withLock { $0 } == 1)
        #expect(test.writes.withLock { $0 } == 0)
        #expect(test.document.hasUnsavedChanges)
        #expect(test.state.archiveTest.sheet != nil)
        #expect(test.settings.policy == .ask)
        await test.close()
    }

    @Test func cancelOnTheQuestionSavesAndStoresNothing() async throws {
        let test = try await openEdited(nil) { ArchiveTestOutcomeTests.clean }
        await test.state.save()
        test.state.cancelTestBeforeReplaceQuestion()
        #expect(!test.state.testBeforeReplaceQuestion)
        // A late answer does nothing.
        await test.state.answerTestBeforeReplaceQuestion(.test)
        #expect(test.testRuns.withLock { $0 } == 0)
        #expect(test.writes.withLock { $0 } == 0)
        #expect(test.document.hasUnsavedChanges)
        #expect(test.defaults.string(forKey: TestBeforeReplaceSettings.key) == nil)
        await test.close()
    }

    @Test func neverTestSavesWithoutTesting() async throws {
        let test = try await openEdited(.neverTest) { ArchiveTestOutcomeTests.damaged }
        await test.state.save()
        #expect(test.testRuns.withLock { $0 } == 0)
        #expect(test.writes.withLock { $0 } == 1)
        await test.close()
    }

    /// An original that lists nothing (a new archive, or an empty one) has nothing a save could lose: Ask and
    /// Always Test save at once, with no question and no test.
    /// Mutant: `replacesListedOriginal` without its `entries.isEmpty` check.
    @Test(arguments: [TestBeforeReplacePolicy?.none, .alwaysTest])
    func emptyOriginalSavesWithoutQuestionOrTest(_ policy: TestBeforeReplacePolicy?) async throws {
        let test = try await openEdited(policy, empty: true) { ArchiveTestOutcomeTests.damaged }
        #expect(test.state.model?.reader?.entries.isEmpty == true)
        await test.state.save()
        #expect(!test.state.testBeforeReplaceQuestion)
        #expect(test.testRuns.withLock { $0 } == 0)
        #expect(test.writes.withLock { $0 } == 1)
        #expect(test.state.archiveTest.sheet == nil)
        #expect(test.settings.policy == (policy ?? .ask))
        await test.close()
    }

    /// A nested archive's copy is never saved in place: Save is Save a Copy…, with no question or test.
    @Test func nestedCopySkipsTheQuestion() async throws {
        let test = try await openEdited(nil) { ArchiveTestOutcomeTests.damaged }
        test.document.isNestedCopy = true
        await test.state.save()
        #expect(!test.state.testBeforeReplaceQuestion)
        #expect(test.state.saveAsCopyRequest != nil)
        #expect(test.testRuns.withLock { $0 } == 0)
        #expect(test.writes.withLock { $0 } == 0)
        await test.close()
    }

    /// A refused save with no unsaved changes says only "Not saved: the original was kept." (as on the Mac):
    /// Save a Copy… would have nothing of the user's to keep. With unsaved changes it names Save a Copy….
    @Test(arguments: [false, true])
    func refusedSaveNoteNamesSaveACopyOnlyWithUnsavedChanges(hasUnsavedChanges: Bool) {
        let outcome = ArchiveTestOutcome(result: .success(ArchiveTestOutcomeTests.damaged), isCancelled: false,
                                         archiveName: "x.zip", format: .zip, hasUnsavedChanges: hasUnsavedChanges,
                                         refusedSave: true, appName: "Lutik")
        guard case .problems(_, let note, _) = outcome else {
            Issue.record("expected .problems, got \(outcome)")
            return
        }
        #expect(note == (hasUnsavedChanges ? TestBeforeReplaceSettings.notSavedUseSaveACopyNote
                                           : TestBeforeReplaceSettings.notSavedLine))
    }

    /// No Test Archive while a Save is pending (between ⌘S and its question, test or write): here Save's clean
    /// test of the original has ended and its write is held.
    @Test(.timeLimit(.minutes(1))) func noTestArchiveWhileASaveIsPending() async throws {
        let writeGate = OpenGate()
        let test = try await openEdited(.alwaysTest, beforeWrite: { await writeGate.pass() }) {
            ArchiveTestOutcomeTests.clean
        }
        let state = test.state
        #expect(state.canTestArchive)
        let saving = Task { await state.save() }
        try await waitUntil { writeGate.arrivals == 1 }
        #expect(test.testRuns.withLock { $0 } == 1)
        #expect(!state.isTestingBeforeSave)
        #expect(!state.canTestArchive)
        await state.testArchive()
        #expect(test.testRuns.withLock { $0 } == 1)
        writeGate.open()
        await saving.value
        try await waitUntil { !test.document.hasUnsavedChanges && !state.isSaving }
        try await waitUntil { state.canTestArchive }
        #expect(state.canTestArchive)
        #expect(test.writes.withLock { $0 } == 1)
        await test.close()
    }
}

/// `FakeReader` whose test answers `tests`.
private struct SaveTestedReader: ArchiveReading {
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
