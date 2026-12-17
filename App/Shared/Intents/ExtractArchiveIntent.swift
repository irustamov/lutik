import AppIntents
import Foundation
import KernirCore

/// Shortcuts' Extract Archive: the archive's files and folders, for a following action to save.
/// A thin layer over `ShortcutArchiveActions.extract`; Shortcuts shows the engine's progress.
struct ExtractArchiveIntent: AppIntent, ProgressReportingIntent {
    static let title: LocalizedStringResource = LocalizedStringResource("Extract Archive", table: "Intents")
    static let description: IntentDescription? = IntentDescription(
        LocalizedStringResource("Extracts the files and folders in an archive.", table: "Intents"))
    static let openAppWhenRun: Bool = false

    // Literals, not shared constants (AppIntents reads them at build time): keep the types and the
    // password help the same as ListArchiveContentsIntent's and TestArchiveIntent's.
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

    @Parameter(title: LocalizedStringResource("Only These Items", table: "Intents"),
               description: LocalizedStringResource("Paths inside the archive to extract, such as “docs/readme.md”. Leave it empty to extract everything.", table: "Intents"))
    var onlyItems: [String]?

    static var parameterSummary: some ParameterSummary {
        Summary("Extract \(\.$archive)", table: "Intents")
    }

    /// The dialog is what Siri and Spotlight show and say, and what a Shortcuts chain shows when Show
    /// When Run is on: "Extracted N items." (or "No files to return..." for none; without one a run from Siri or Spotlight ends
    /// silently). N counts the files returned: the top-level items, or the named ones.
    func perform() async throws -> some IntentResult & ReturnsValue<[IntentFile]> & ProvidesDialog {
        do {
            let files = try await Self.run(archive: archive, password: password, onlyItems: onlyItems,
                                           progress: ShortcutProgress(progress).handler)
            return .result(value: files, dialog: IntentDialog(Self.resultDialog(itemCount: files.count).resource))
        } catch ShortcutActionError.passwordNeeded {
            throw $password.needsValueError(IntentDialog(
                LocalizedStringResource("This archive is password protected. Enter its password.", table: "Intents")))
        }
    }

    /// Which dialog follows a run. Nothing to return happens when the archive is empty or holds only
    /// Finder metadata (__MACOSX, ._ files), or when every named item is a link (never returned) or
    /// lies under one. A named item that matches nothing is an error (`ArchiveError.entryNotFound`),
    /// not an empty result.
    enum ResultDialog: Equatable {
        case empty
        case extracted(Int)

        var resource: LocalizedStringResource {
            switch self {
            case .empty:
                LocalizedStringResource("No files to return. The archive may be empty or hold only links, which are left out.", table: "Intents")
            case .extracted(let count):
                LocalizedStringResource("Extracted \(count) items.", table: "Intents")
            }
        }
    }

    static func resultDialog(itemCount: Int) -> ResultDialog {
        itemCount == 0 ? .empty : .extracted(itemCount)
    }

    /// `perform()`'s work, callable from tests: first the sweep of stale output
    /// (`ShortcutArchiveActions.sweep`), then the extracted items as files: the top-level ones, or
    /// with `onlyItems` the named ones. `progress` gets the engine's (`ShortcutProgress`). The
    /// engine's cancel (`ArchiveError.cancelled`) is a `CancellationError`: Shortcuts stops quietly.
    static func run(archive: IntentFile, password: String?, onlyItems: [String]?,
                    progress: ArchiveProgressHandler? = nil,
                    workspace: ShortcutWorkspace = ShortcutWorkspace()) async throws -> [IntentFile] {
        ShortcutArchiveActions.sweep(workspace: workspace)
        do {
            let urls = try await ShortcutsIntentFile.withLocalURL(of: archive, in: workspace.root) { url in
                try await ShortcutArchiveActions.extract(archive: url, password: password, onlyItems: onlyItems,
                                                         progress: progress, workspace: workspace)
            }
            return urls.map { IntentFile(fileURL: $0, filename: $0.lastPathComponent) }
        } catch ArchiveError.cancelled {
            throw CancellationError()
        }
    }
}
