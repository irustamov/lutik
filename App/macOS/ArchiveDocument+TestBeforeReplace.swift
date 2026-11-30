import AppKit
import KernirCore

/// "Test before replacing the original": a save that repacks the archive over its original first tests the
/// original as File > Test Archive does (its own "Testing …" sheet, not the save's), as the setting says
/// (Ask, Always Test, Never Test). Damage or items never reached keep the original and show the result, which
/// says nothing was saved; a clean test saves.
extension ArchiveDocument {
    /// The user's answer to "Test before replacing it?".
    struct TestBeforeReplaceAnswer: Equatable {
        var test: Bool
        /// "Don't ask again": the answer becomes the setting.
        var remember: Bool
    }

    /// Where the setting is read and a remembered answer stored; tests use their own suite.
    static var testBeforeReplaceDefaults: UserDefaults = .standard

    /// Answers the question in place of the alert sheet (tests): called with the archive's name and the reply,
    /// nil for Cancel.
    static var testBeforeReplaceAnswer: (@MainActor (_ name: String, _ reply: @escaping @MainActor (TestBeforeReplaceAnswer?) -> Void) -> Void)?

    /// Asks or tests as the setting says, then tells `done` whether to replace the original: false when the
    /// test found damage or items it never reached, or couldn't read the original (its result shows, saying
    /// nothing was saved), or was cancelled, or the question was. Always calls `done`, once: NSDocument's save
    /// waits for it.
    func testBeforeReplacing(_ reader: any ArchiveReading, in window: NSWindow, actions: ArchiveActions,
                             done: @escaping @MainActor (Bool) -> Void) {
        let settings = TestBeforeReplaceSettings(defaults: Self.testBeforeReplaceDefaults)
        let test = { [weak self] in
            let testedModel = self?.model.map { TestedArchiveModel($0) }
            actions.runTest(reader, testedModel: testedModel) { verdict in done(verdict == .replace) }
        }
        switch TestBeforeReplaceSettings.step(settings.policy) {
        case .save:
            done(true)
        case .test:
            test()
        case .ask:
            let name = fileURL?.lastPathComponent ?? displayName ?? reader.url.lastPathComponent
            askToTest(name, in: window) { answer in
                // Cancel: no save, and nothing remembered.
                guard let answer else { return done(false) }
                if answer.remember {
                    settings.policy = TestBeforeReplaceSettings.rememberedPolicy(testing: answer.test)
                }
                if answer.test { test() } else { done(true) }
            }
        }
    }

    private func askToTest(_ name: String, in window: NSWindow,
                           reply: @escaping @MainActor (TestBeforeReplaceAnswer?) -> Void) {
        if let answer = Self.testBeforeReplaceAnswer {
            answer(name, reply)
            return
        }
        // After the save panel's sheet, when there was one.
        window.whenNoSheetAttached {
            let alert = NSAlert()
            alert.messageText = String(localized: "Test “\(name)” before replacing it?",
                                       comment: "Alert before a save replaces the original archive. %@ = the archive's name.")
            alert.informativeText = String(localized: "Saving writes the archive again; items in a damaged original that can’t be read would be lost.",
                                           comment: "Alert before a save replaces the original archive: why to test it first.")
            alert.addButton(withTitle: String(localized: "Test and Save",
                                              comment: "Alert before a save replaces the original archive: the default button. Tests the original, then saves if it has no damage."))
            alert.addButton(withTitle: String(localized: "Save Without Testing",
                                              comment: "Alert before a save replaces the original archive: saves at once."))
            // The app's one "Cancel" string (its comment as everywhere else).
            let cancel = alert.addButton(withTitle: String(localized: "Cancel",
                comment: "Cancel button of the password sheet, the progress sheet (stops the operation), the read-only volume alert, and the alert after a Finder service (“Extract Here with Lutik”, “Compress with Lutik”) couldn't write in its folder."))
            cancel.keyEquivalent = "\u{1b}"
            alert.showsSuppressionButton = true
            alert.beginSheetModal(for: window) { response in
                guard response != .alertThirdButtonReturn else { return reply(nil) }
                let remember = alert.suppressionButton?.state == .on
                reply(TestBeforeReplaceAnswer(test: response != .alertSecondButtonReturn, remember: remember))
            }
        }
    }
}
