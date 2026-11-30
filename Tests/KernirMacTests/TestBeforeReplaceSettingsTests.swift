import Foundation
import Testing
@testable import Kernir
import KernirCore

/// The "test before replacing the original" setting and what a save does with the test's result
/// (TestBeforeReplaceSettings).
struct TestBeforeReplaceSettingsTests {
    private func withSettings(_ body: (TestBeforeReplaceSettings, UserDefaults) -> Void) {
        let (defaults, suite) = makeTestDefaults("TestBeforeReplaceSettingsTests")
        defer { removeTestDefaults(defaults, suite: suite) }
        body(TestBeforeReplaceSettings(defaults: defaults), defaults)
    }

    private func report(failures: [ArchiveError] = [], notChecked: [String] = []) -> ArchiveTestReport {
        ArchiveTestReport(checkedCount: 3,
                          failures: failures.enumerated().map {
                              ArchiveTestFailure(path: "file\($0.offset)", error: $0.element, sameBlockPaths: [])
                          },
                          notChecked: notChecked, coverage: .dataChecksums)
    }

    @Test func key() {
        #expect(TestBeforeReplaceSettings.key == "KernirTestBeforeReplace")
    }

    @Test func asksByDefault() {
        withSettings { settings, _ in
            #expect(settings.policy == .ask)
        }
    }

    @Test func storesThePolicy() {
        withSettings { settings, defaults in
            settings.policy = .neverTest
            #expect(defaults.string(forKey: TestBeforeReplaceSettings.key) == "neverTest")
            #expect(TestBeforeReplaceSettings(defaults: defaults).policy == .neverTest)
            settings.policy = .alwaysTest
            #expect(TestBeforeReplaceSettings(defaults: defaults).policy == .alwaysTest)
        }
    }

    /// A launch argument arrives as a string; an unknown one asks.
    @Test func readsAStringAndFallsBackToAsk() {
        withSettings { settings, defaults in
            defaults.set("alwaysTest", forKey: TestBeforeReplaceSettings.key)
            #expect(settings.policy == .alwaysTest)
            defaults.set("sometimes", forKey: TestBeforeReplaceSettings.key)
            #expect(settings.policy == .ask)
        }
    }

    @Test func steps() {
        #expect(TestBeforeReplaceSettings.step(.ask) == .ask)
        #expect(TestBeforeReplaceSettings.step(.alwaysTest) == .test)
        #expect(TestBeforeReplaceSettings.step(.neverTest) == .save)
    }

    @Test func rememberedAnswers() {
        #expect(TestBeforeReplaceSettings.rememberedPolicy(testing: true) == .alwaysTest)
        #expect(TestBeforeReplaceSettings.rememberedPolicy(testing: false) == .neverTest)
    }

    @Test func cleanReportReplaces() {
        #expect(TestBeforeReplaceSettings.verdict(.success(report()), isCancelled: false) == .replace)
    }

    /// Items needing a password the test didn't have aren't damage.
    @Test func passwordOnlyProblemsReplace() {
        let problems = report(failures: [.passwordRequired, .wrongPassword, .unsupportedEncryption(.sevenZip)])
        #expect(TestBeforeReplaceSettings.verdict(.success(problems), isCancelled: false) == .replace)
    }

    @Test func damageKeepsTheOriginal() {
        let damaged = report(failures: [.passwordRequired, .corrupted("CRC mismatch")])
        #expect(TestBeforeReplaceSettings.verdict(.success(damaged), isCancelled: false) == .keepOriginal)
    }

    /// Truncation may show only as items never reached.
    @Test func itemsNeverReachedKeepTheOriginal() {
        let truncated = report(notChecked: ["late.txt"])
        #expect(TestBeforeReplaceSettings.verdict(.success(truncated), isCancelled: false) == .keepOriginal)
        let damaged = report(failures: [.corrupted("CRC mismatch")], notChecked: ["late.txt"])
        #expect(TestBeforeReplaceSettings.verdict(.success(damaged), isCancelled: false) == .keepOriginal)
    }

    /// A solid 7z read with a wrong password fails one item and never reaches the rest of its block: untestable,
    /// not damage, or Always Test would refuse every save of an undamaged archive.
    @Test func passwordOnlyProblemsWithItemsNeverReachedReplace() {
        let locked = report(failures: [.wrongPassword], notChecked: ["b.txt", "c.txt"])
        #expect(TestBeforeReplaceSettings.verdict(.success(locked), isCancelled: false) == .replace)
        let mixed = report(failures: [.passwordRequired, .unsupportedEncryption(.sevenZip)], notChecked: ["b.txt"])
        #expect(TestBeforeReplaceSettings.verdict(.success(mixed), isCancelled: false) == .replace)
    }

    @Test(arguments: [ArchiveError.passwordRequired, .wrongPassword, .unsupportedEncryption(.zip),
                      .notImplemented, .unsupportedFormat])
    func untestableOriginalReplaces(_ error: ArchiveError) {
        #expect(TestBeforeReplaceSettings.verdict(.failure(error), isCancelled: false) == .replace)
    }

    @Test(arguments: [ArchiveError.io("read failed"), .corrupted("bad header")])
    func unreadableOriginalIsKept(_ error: ArchiveError) {
        #expect(TestBeforeReplaceSettings.verdict(.failure(error), isCancelled: false) == .keepOriginal)
    }

    @Test func cancellationCancels() {
        #expect(TestBeforeReplaceSettings.verdict(.success(report()), isCancelled: true) == .cancelled)
        #expect(TestBeforeReplaceSettings.verdict(.failure(ArchiveError.cancelled), isCancelled: false) == .cancelled)
        #expect(TestBeforeReplaceSettings.verdict(.failure(CancellationError()), isCancelled: false) == .cancelled)
        let damaged = report(failures: [.corrupted("CRC mismatch")])
        #expect(TestBeforeReplaceSettings.verdict(.success(damaged), isCancelled: true) == .cancelled)
    }
}
