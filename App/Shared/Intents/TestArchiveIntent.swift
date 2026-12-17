import AppIntents
import Foundation
import KernirCore

/// Shortcuts' Test Archive: reads every item of an archive and returns an Archive Test Result (Is
/// Intact, Report). A thin layer over `ShortcutArchiveActions.test`; it writes nothing. Shortcuts
/// shows the engine's progress.
struct TestArchiveIntent: AppIntent, ProgressReportingIntent {
    static let title: LocalizedStringResource = LocalizedStringResource("Test Archive", table: "Intents")
    static let description: IntentDescription? = IntentDescription(
        LocalizedStringResource("Checks that every item in an archive can be read without errors, and reports the damaged ones.",
                                table: "Intents"))
    static let openAppWhenRun: Bool = false

    // Literals, not shared constants: AppIntents reads parameter titles, descriptions and types at
    // build time (Metadata.appintents), and a constant defined elsewhere may not be read there.
    // Keep the types and the password help the same as ExtractArchiveIntent's and ListArchiveContentsIntent's.
    // Split parts still come in: "com.kernir.archive-volume" (.001, .z01) isn't listed, but it conforms
    // to "public.archive", which is, and .partN.rar parts are RAR archives. Shortcuts grants access to
    // the one file it passes, not its sibling volumes, so a part fails at open with the engine's
    // missing-part error (ArchiveVolumeError).
    @Parameter(title: LocalizedStringResource("Archive", table: "Intents"),
               supportedTypeIdentifiers: ["public.archive", "public.zip-archive", "org.7-zip.7-zip-archive",
                                          "com.rarlab.rar-archive", "public.tar-archive", "org.gnu.gnu-tar-archive",
                                          "org.gnu.gnu-zip-archive", "org.gnu.gnu-zip-tar-archive",
                                          "public.bzip2-archive", "public.tar-bzip2-archive", "org.tukaani.xz-archive",
                                          "org.tukaani.tar-xz-archive", "com.facebook.zst-archive", "public.iso-image",
                                          "public.cpio-archive", "com.apple.xar-archive", "com.microsoft.cab",
                                          "cx.c3.lha-archive", "com.sun.java-archive"])
    var archive: IntentFile

    @Parameter(title: LocalizedStringResource("Password", table: "Intents"),
               description: LocalizedStringResource("A password typed here is saved in plain text in the shortcut. Leave it empty and Shortcuts asks for it when the archive needs one.", table: "Intents"))
    var password: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Test \(\.$archive)", table: "Intents")
    }

    /// The dialog is what Siri and Spotlight show and say, and what a Shortcuts chain (a Finder Quick
    /// Action, say) shows when Show When Run is on: without one a run from Siri or Spotlight ends
    /// silently. It is always the result's headline ("No problems found in “x.zip”", "“x.zip” is damaged").
    func perform() async throws -> some IntentResult & ReturnsValue<ArchiveTestResultEntity> & ProvidesDialog {
        do {
            let result = try await Self.run(archive: archive, password: password,
                                            progress: ShortcutProgress(progress).handler)
            return .result(value: result,
                           dialog: IntentDialog(LocalizedStringResource("\(result.headline)", table: "Intents")))
        } catch ShortcutActionError.passwordNeeded {
            throw $password.needsValueError(IntentDialog(
                LocalizedStringResource("This archive is password protected. Enter its password.", table: "Intents")))
        }
    }

    /// `perform()`'s work, callable from tests: first the sweep of stale output
    /// (`ShortcutArchiveActions.sweep`), then the test's result. `progress` gets the engine's
    /// (`ShortcutProgress`). The engine's cancel (`ArchiveError.cancelled`) is a `CancellationError`:
    /// Shortcuts stops quietly.
    static func run(archive: IntentFile, password: String?, progress: ArchiveProgressHandler? = nil,
                    workspace: ShortcutWorkspace = ShortcutWorkspace()) async throws -> ArchiveTestResultEntity {
        ShortcutArchiveActions.sweep(workspace: workspace)
        do {
            let result = try await ShortcutsIntentFile.withLocalURL(of: archive, in: workspace.root) { url in
                try await ShortcutArchiveActions.test(archive: url, password: password, progress: progress,
                                                      workspace: workspace)
            }
            return ArchiveTestResultEntity(result: result)
        } catch ArchiveError.cancelled {
            throw CancellationError()
        }
    }
}
