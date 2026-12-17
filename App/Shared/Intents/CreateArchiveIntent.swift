import AppIntents
import Foundation
import KernirCore

/// Create Archive's Format choices: every format Kernir writes (`ArchiveFormat.writable`), ZIP first.
enum ShortcutArchiveFormat: String, AppEnum, CaseIterable {
    case zip, sevenZip, tar, tarGzip, tarBzip2, tarXz

    static var typeDisplayRepresentation: TypeDisplayRepresentation {
        TypeDisplayRepresentation(name: LocalizedStringResource("Archive Format", table: "Intents"))
    }

    // Literals: AppIntents reads them at build time. The names are ArchiveFormat.displayName's.
    static var caseDisplayRepresentations: [ShortcutArchiveFormat: DisplayRepresentation] {
        [.zip: DisplayRepresentation(title: LocalizedStringResource("ZIP", table: "Intents")),
         .sevenZip: DisplayRepresentation(title: LocalizedStringResource("7z", table: "Intents")),
         .tar: DisplayRepresentation(title: LocalizedStringResource("TAR", table: "Intents")),
         .tarGzip: DisplayRepresentation(title: LocalizedStringResource("TAR.GZ", table: "Intents")),
         .tarBzip2: DisplayRepresentation(title: LocalizedStringResource("TAR.BZ2", table: "Intents")),
         .tarXz: DisplayRepresentation(title: LocalizedStringResource("TAR.XZ", table: "Intents"))]
    }

    var format: ArchiveFormat {
        switch self {
        case .zip: .zip
        case .sevenZip: .sevenZip
        case .tar: .tar
        case .tarGzip: .tarGzip
        case .tarBzip2: .tarBzip2
        case .tarXz: .tarXz
        }
    }
}

/// Shortcuts' Create Archive: files and folders in, one new archive out, for a following action to
/// save. A thin layer over `ShortcutArchiveActions.create`; Shortcuts shows the engine's progress.
struct CreateArchiveIntent: AppIntent, ProgressReportingIntent {
    static let title: LocalizedStringResource = LocalizedStringResource("Create Archive", table: "Intents")
    static let description: IntentDescription? = IntentDescription(
        LocalizedStringResource("Compresses files and folders into a new archive.", table: "Intents"))
    static let openAppWhenRun: Bool = false

    @Parameter(title: LocalizedStringResource("Files", table: "Intents"),
               supportedTypeIdentifiers: ["public.item"])
    var files: [IntentFile]

    @Parameter(title: LocalizedStringResource("Format", table: "Intents"), default: .zip)
    var format: ShortcutArchiveFormat

    @Parameter(title: LocalizedStringResource("Archive Name", table: "Intents"),
               description: LocalizedStringResource("The new archive's name. Leave it empty to name it after the file or folder, or “Archive” for several.", table: "Intents"))
    var name: String?

    // An optional field with a plain-text warning. Empty means no encryption here: there is nothing to ask for.
    @Parameter(title: LocalizedStringResource("Password", table: "Intents"),
               description: LocalizedStringResource("Encrypts the archive (AES-256; ZIP and 7z only). A password typed here is saved in plain text in the shortcut. Leave it empty for no encryption.", table: "Intents"))
    var password: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Create \(\.$format) archive from \(\.$files)", table: "Intents")
    }

    /// The dialog is what Siri and Spotlight show and say, and what a Shortcuts chain shows when Show
    /// When Run is on: "Created <name>." (without one a run from Siri or Spotlight ends silently).
    func perform() async throws -> some IntentResult & ReturnsValue<IntentFile> & ProvidesDialog {
        let file = try await Self.run(files: files, format: format, name: name, password: password,
                                      progress: ShortcutProgress(progress).handler)
        let created = file.filename
        return .result(value: file,
                       dialog: IntentDialog(LocalizedStringResource("Created \(created).", table: "Intents")))
    }

    /// `perform()`'s work, callable from tests: first the sweep of stale output
    /// (`ShortcutArchiveActions.sweep`), then the new archive as a file. Files that come as data
    /// are copied in under their filenames for the time of the run (`ShortcutsIntentFile`).
    /// `progress` gets the engine's (`ShortcutProgress`). The engine's cancel
    /// (`ArchiveError.cancelled`) is a `CancellationError`: Shortcuts stops quietly.
    static func run(files: [IntentFile], format: ShortcutArchiveFormat, name: String?, password: String?,
                    progress: ArchiveProgressHandler? = nil,
                    workspace: ShortcutWorkspace = ShortcutWorkspace()) async throws -> IntentFile {
        ShortcutArchiveActions.sweep(workspace: workspace)
        do {
            let url = try await ShortcutsIntentFile.withLocalURLs(of: files, in: workspace.root) { urls in
                try await ShortcutArchiveActions.create(items: urls, format: format.format, name: name,
                                                        password: password, progress: progress, workspace: workspace)
            }
            return IntentFile(fileURL: url, filename: url.lastPathComponent)
        } catch ArchiveError.cancelled {
            throw CancellationError()
        }
    }
}
