import AppIntents
import Foundation
import KernirCore

/// Shortcuts' List Archive Contents: the archive's items as Archive Item values, without Finder
/// metadata. A thin layer over `ShortcutArchiveActions.list`; it writes nothing. Not a
/// `ProgressReportingIntent`: listing reports no progress (the engine's open takes no handler).
struct ListArchiveContentsIntent: AppIntent {
    static let title: LocalizedStringResource = LocalizedStringResource("List Archive Contents", table: "Intents")
    static let description: IntentDescription? = IntentDescription(
        LocalizedStringResource("Lists the files and folders in an archive, with their path, size and date.",
                                table: "Intents"))
    static let openAppWhenRun: Bool = false

    // Literals, not shared constants: AppIntents reads parameter titles, descriptions and types at
    // build time (Metadata.appintents), and a constant defined elsewhere may not be read there.
    // Keep the types and the password help the same as ExtractArchiveIntent's and TestArchiveIntent's.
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
        Summary("List the contents of \(\.$archive)", table: "Intents")
    }

    /// The dialog is what Siri and Spotlight show and say, and what a Shortcuts chain shows when Show
    /// When Run is on: "N items" (without one a run from Siri or Spotlight ends silently).
    func perform() async throws -> some IntentResult & ReturnsValue<[ArchiveItemEntity]> & ProvidesDialog {
        do {
            let items = try await Self.run(archive: archive, password: password)
            return .result(value: items,
                           dialog: IntentDialog(LocalizedStringResource("\(items.count) items", table: "Intents")))
        } catch ShortcutActionError.passwordNeeded {
            throw $password.needsValueError(IntentDialog(
                LocalizedStringResource("This archive is password protected. Enter its password.", table: "Intents")))
        }
    }

    /// `perform()`'s work, callable from tests: first the sweep of stale output
    /// (`ShortcutArchiveActions.sweep`), then the archive's items in its order, each with its
    /// position in the id (`ArchiveItemEntity`). The engine's cancel (`ArchiveError.cancelled`) is a
    /// `CancellationError`: Shortcuts stops quietly.
    static func run(archive: IntentFile, password: String?,
                    workspace: ShortcutWorkspace = ShortcutWorkspace()) async throws -> [ArchiveItemEntity] {
        ShortcutArchiveActions.sweep(workspace: workspace)
        do {
            let items = try await ShortcutsIntentFile.withLocalURL(of: archive, in: workspace.root) { url in
                try await ShortcutArchiveActions.list(archive: url, password: password, workspace: workspace)
            }
            return items.enumerated().map { index, item in ArchiveItemEntity(item: item, index: index) }
        } catch ArchiveError.cancelled {
            throw CancellationError()
        }
    }
}
