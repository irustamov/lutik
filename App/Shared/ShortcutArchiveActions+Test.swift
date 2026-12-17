import Foundation
import KernirCore

/// What Shortcuts' Test Archive returns (the intent maps it to `ArchiveTestResultEntity`).
struct ShortcutTestResult: Equatable, Sendable {
    /// Every entry read to its end without error (`ArchiveTestReport.isClean`).
    var isIntact: Bool
    /// The result's first line, as the app's Test Archive titles it: "No problems found in “x.zip”",
    /// "“x.zip” is damaged" or "Some items in “x.zip” couldn’t be checked" (`ArchiveTestSummary.title`).
    var headline: String
    /// The app's Copy Report text (`ArchiveTestSummary.reportText`): the headline, the counts, each
    /// failing path with its reason, the paths never reached, and what the test could vouch for.
    var report: String
}

extension ShortcutArchiveActions {
    /// Reads every entry of `archive` to its end (`ArchiveReading.test`) and reports the result in
    /// the app's own words (`ArchiveTestSummary`, table "Shared"). Writes nothing. Finder metadata
    /// is tested too: damage there is damage to the file.
    /// Passwords as in `extract`: `password` when not empty, else one remembered for this very
    /// path. An archive that needs one and has none, or whose remembered one is wrong, throws
    /// `ShortcutActionError.passwordNeeded`, whether the engine says so when opening, when testing,
    /// or in the report's rows (Shortcuts asks instead of reporting entries it couldn't decrypt).
    /// A typed wrong password is `ArchiveError.wrongPassword`: when opening or testing throws it, or
    /// when every row is a wrong password and no entry read. Rows a typed password couldn't decrypt
    /// next to entries it read stay in the report (zip entries may use different passwords).
    /// Cancellation passes through. The intent calls `sweep(workspace:)` first; this doesn't.
    static func test(archive: URL, password: String?, progress: ArchiveProgressHandler?,
                     workspace: ShortcutWorkspace = ShortcutWorkspace()) async throws -> ShortcutTestResult {
        let (reader, passwordUse) = try await openReader(archive, password: password, workspace: workspace)
        try Task.checkCancellation()
        let report: ArchiveTestReport
        do {
            report = try await reader.test(progress: progress)
        } catch let error as ArchiveError where passwordUse.asksAgain(for: error) {
            throw ShortcutActionError.passwordNeeded
        }
        try Task.checkCancellation()
        if report.failures.contains(where: { passwordUse.asksAgain(for: $0.error) }) {
            throw ShortcutActionError.passwordNeeded
        }
        if !passwordUse.isNone, report.checkedCount == 0, !report.failures.isEmpty,
           report.failures.allSatisfy({ $0.error == .wrongPassword }) {
            throw ArchiveError.wrongPassword
        }
        let summary = ArchiveTestSummary(report: report, archiveName: archive.lastPathComponent, format: reader.format)
        return ShortcutTestResult(isIntact: report.isClean, headline: summary.title, report: summary.reportText)
    }
}
