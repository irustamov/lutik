import Foundation
import KernirCore

/// Whether a save that repacks an archive over its original tests the original first: a damaged original
/// would lose what can't be read when it is written again. Settings: Ask (the default), Always Test,
/// Never Test.
enum TestBeforeReplacePolicy: String, CaseIterable, Sendable {
    case ask
    case alwaysTest
    case neverTest
}

/// The "test before replacing the original" setting, in the app's defaults, and what a save does with it.
/// Pure: no UI.
struct TestBeforeReplaceSettings {
    static let key = "KernirTestBeforeReplace"

    let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Read with `string(forKey:)`, so a launch argument (`-KernirTestBeforeReplace neverTest`) counts too.
    /// Unset or unknown: Ask.
    var policy: TestBeforeReplacePolicy {
        get { defaults.string(forKey: Self.key).flatMap(TestBeforeReplacePolicy.init(rawValue:)) ?? .ask }
        nonmutating set { defaults.set(newValue.rawValue, forKey: Self.key) }
    }

    /// What a save over the original does first.
    enum Step: Equatable {
        /// Ask whether to test.
        case ask
        /// Test the original, then save if it reads.
        case test
        /// Save without testing.
        case save
    }

    static func step(_ policy: TestBeforeReplacePolicy) -> Step {
        switch policy {
        case .ask: .ask
        case .alwaysTest: .test
        case .neverTest: .save
        }
    }

    /// The policy an answer stores when the user checks "Don't ask again".
    static func rememberedPolicy(testing: Bool) -> TestBeforeReplacePolicy {
        testing ? .alwaysTest : .neverTest
    }

    /// What the test of the original means for the save.
    enum Verdict: Equatable, Sendable {
        /// The original reads (or can't be tested, as without its password): replace it.
        case replace
        /// The original has damage, items never reached, or couldn't be read: keep it, show the result.
        case keepOriginal
        /// The test was cancelled: no save, nothing shown.
        case cancelled
    }

    /// - Parameters:
    ///   - result: what `ArchiveReading.test(progress:)` returned or threw.
    ///   - isCancelled: the test's task was cancelled.
    static func verdict(_ result: Result<ArchiveTestReport, any Error>, isCancelled: Bool) -> Verdict {
        if isCancelled { return .cancelled }
        switch result {
        case .success(let report):
            guard report.failures.allSatisfy({ isEncryptionProblem($0.error) }) else { return .keepOriginal }
            // Only password problems: what they left unread (a solid 7z's block) couldn't be tested either.
            // Without any, a truncated archive may show only as items never reached.
            return report.failures.isEmpty && !report.notChecked.isEmpty ? .keepOriginal : .replace
        case .failure(let error):
            if error is CancellationError { return .cancelled }
            guard let error = error as? ArchiveError else { return .keepOriginal }
            switch error {
            case .cancelled:
                return .cancelled
            // Not damage: the save reads with the archive's own password; a reader without a test can't tell.
            case .passwordRequired, .wrongPassword, .unsupportedEncryption, .notImplemented, .unsupportedFormat:
                return .replace
            default:
                return .keepOriginal
            }
        }
    }

    // MARK: - A refused save

    /// iOS: under the result of the test that refused a save (`Verdict.keepOriginal`: damage or items never
    /// reached), in place of Test Archive's unsaved-changes note. The Mac's sibling names Save As….
    static var notSavedUseSaveACopyNote: String {
        String(localized: "Not saved: the original was kept. To keep your changes, use Save a Copy…",
               table: "Shared",
               comment: "iOS, the result sheet of the test a Save ran on the original archive before replacing it: the test found problems, so nothing was saved and the original archive is unchanged. Save a Copy… is the More menu command that writes the edits to a new file.")
    }

    /// The Mac's sibling of `notSavedUseSaveACopyNote`: under the result (sheet or alert) of the test that
    /// refused a save, in place of Test Archive's unsaved-changes note.
    static var notSavedUseSaveAsNote: String {
        String(localized: "Not saved: the original was kept. To keep your changes, use Save As…",
               table: "Shared",
               comment: "Mac, the result of the test a Save ran on the original archive before replacing it: the test found problems, so nothing was saved and the original archive is unchanged. Save As… is the File menu command that writes the edits to a new file.")
    }

    /// The "Couldn't test" alert (the original couldn't be read, or another task kept the test from starting)
    /// after a Save that tests the original first: added under the reason.
    static var notSavedLine: String {
        String(localized: "Not saved: the original was kept.",
               table: "Shared",
               comment: "Alert “Couldn't test” after a Save that tests the original archive before replacing it: nothing was saved and the original archive is unchanged.")
    }

    /// An entry that needs a (right) password, which the test may not have had: not damage.
    private static func isEncryptionProblem(_ error: ArchiveError) -> Bool {
        switch error {
        case .passwordRequired, .wrongPassword, .unsupportedEncryption: true
        default: false
        }
    }
}
