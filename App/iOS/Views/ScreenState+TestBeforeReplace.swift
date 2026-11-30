import Foundation
import KernirCore

/// "Test before replacing the original" on iOS: Save, writing the archive over its original in place, first
/// tests the original as Test Archive does, as the setting says (Ask, Always Test, Never Test;
/// `TestBeforeReplaceSettings`). Damage, items never reached or an unreadable original keep the original, the
/// document stays unsaved and the result shows, saying nothing was saved; a clean test saves. Not for a nested
/// archive's copy (Save is Save a Copy…), Save a Copy, nor an archive with nothing listed yet (a new one):
/// nothing there could be lost.
///
/// Always Test covers explicit Saves only (the bar button, ⌘S). Close and UIKit's background save
/// (`ArchiveDocument.saveForBackground`) can't be gated: they write untested, and a test running is cancelled
/// (`saveDidStart`), its Save writing nothing.
extension ScreenState {
    /// The answer to "Test “x” before replacing it?".
    enum TestBeforeReplaceAnswer: Equatable {
        case test
        case saveWithoutTesting
        /// Stores Always Test, then tests.
        case alwaysTest
    }

    var testBeforeReplaceSettings: TestBeforeReplaceSettings {
        TestBeforeReplaceSettings(defaults: testBeforeReplaceDefaults)
    }

    /// Save would write edits over an original on disk that lists something.
    private var replacesListedOriginal: Bool {
        guard !isNestedCopy, hasChanges, let reader = model?.reader else { return false }
        return !reader.entries.isEmpty
    }

    /// Save's step before writing in place: asks (the question goes up and this Save ends here), tests the
    /// original, or neither. - Returns: whether the save goes on now.
    func testBeforeReplacingOriginal() async -> Bool {
        guard replacesListedOriginal else { return true }
        switch TestBeforeReplaceSettings.step(testBeforeReplaceSettings.policy) {
        case .save:
            return true
        case .test:
            return await testOriginalBeforeSaving()
        case .ask:
            testBeforeReplaceQuestion = true
            return false
        }
    }

    /// The alert's answer, taken in the button's action: the question goes down, Always Test is stored.
    /// When a save follows, Save stays disabled (`isSavePending`) until `saveAfterTestBeforeReplaceAnswer`,
    /// which the caller runs next, returns.
    /// - Returns: whether the original is tested before the save; nil when no save follows (no question up,
    ///   or edits went off or got saved meanwhile).
    func takeTestBeforeReplaceAnswer(_ answer: TestBeforeReplaceAnswer) -> Bool? {
        guard testBeforeReplaceQuestion else { return nil }
        testBeforeReplaceQuestion = false
        if answer == .alwaysTest { testBeforeReplaceSettings.policy = .alwaysTest }
        guard allowsEditing, hasChanges else { return nil }
        isSavePending = true
        return answer != .saveWithoutTesting
    }

    /// After the answer: the test if asked for, then the save (and its Mac metadata question) if it allows.
    /// Test and Save (or Always Test) while busy is refused: the user asked for the test.
    /// Save stays disabled until it returns (`isSavePending`).
    func saveAfterTestBeforeReplaceAnswer(testing: Bool) async {
        isSavePending = true
        defer { isSavePending = false }
        if testing {
            guard await testOriginalBeforeSaving(refusingWhenBusy: true) else { return }
        }
        await saveOrAskAboutMacMetadata()
    }

    /// `takeTestBeforeReplaceAnswer`, then `saveAfterTestBeforeReplaceAnswer`.
    func answerTestBeforeReplaceQuestion(_ answer: TestBeforeReplaceAnswer) async {
        guard let testing = takeTestBeforeReplaceAnswer(answer) else { return }
        await saveAfterTestBeforeReplaceAnswer(testing: testing)
    }

    /// Cancel: nothing saved, nothing stored; the next Save asks again.
    func cancelTestBeforeReplaceQuestion() {
        testBeforeReplaceQuestion = false
    }

    /// Tests the original under Test Archive's progress sheet, with `isTestingBeforeSave` set meanwhile.
    /// Busy (a test or another operation already running): no test; Save with Always Test goes ahead, as on
    /// the Mac, while an answered Test and Save (`refusingWhenBusy`) is refused with the busy message.
    /// - Returns: whether to save: the original reads (`TestBeforeReplaceSettings.verdict` .replace); false
    ///   when refused (its result or alert shows) or on a cancelled test (a save starting, background, the
    ///   window going).
    private func testOriginalBeforeSaving(refusingWhenBusy: Bool = false) async -> Bool {
        guard !isSaving, !isTestingBeforeSave, let model, let reader = model.reader else { return false }
        guard archiveTest.task == nil, runningOperations == 0, progress == nil else {
            guard refusingWhenBusy else { return true }
            alert = AlertContent(title: couldNotTestTitle,
                                 message: [isBusy ? busyMessage : otherTaskMessage, TestBeforeReplaceSettings.notSavedLine]
                                     .joined(separator: "\n\n"))
            return false
        }
        // A result sheet up describes the file before this save; the save would take it down anyway.
        cancelArchiveTestForSave()
        isTestingBeforeSave = true
        defer { isTestingBeforeSave = false }
        return await testBeforeReplacing(reader, tested: TestedArchiveModel(model)) == .replace
    }
}
