import Foundation
import KernirCore

extension ShortcutArchiveActions {
    /// Writes `items` (files and folders) as a new `format` archive in a fresh `<root>/<uuid>/` and
    /// returns its URL (named by `archiveName`). The writing is `CompressService`'s, into the run's
    /// `.staging-<uuid>` folder; the archive then moves into the run folder, the staging goes, and
    /// the run is dated, locked and held exactly as `extract`'s are. Options are the save panel's
    /// defaults (`ArchiveSaveSettings`: the format's default method and level, Mac metadata and
    /// `.DS_Store` left out). A `password` that isn't empty encrypts with the format's first strong
    /// scheme (AES-256 for ZIP and 7z); a format with none throws `ArchiveError.unsupportedEncryption`
    /// rather than write it unencrypted. Inputs that share a name (ignoring case and Unicode
    /// normalization, as the volumes compare) don't replace each other: the later ones take
    /// Finder-style names inside the archive ("Text 2.txt", "Folder 2"; `entryNames(for:)`).
    /// A top-level input that is a symlink is stored as a link, not followed (as the app's Compress does).
    /// No items throw `ShortcutActionError.nothingToArchive`.
    /// Any failure or cancel (`ArchiveError.cancelled` or `CancellationError`) removes the run
    /// whole: no partial archive is left (a staging that can't be removed after the archive is in
    /// place is only logged: the sweep treats a run with a staging folder as unfinished and clears
    /// it after `maximumUnfinishedAge`, 24 h, not `maximumAge`, 1 h). The intent calls `sweep(workspace:)` first; this doesn't.
    static func create(items: [URL], format: ArchiveFormat, name: String?, password: String?,
                       progress: ArchiveProgressHandler?,
                       workspace: ShortcutWorkspace = ShortcutWorkspace()) async throws -> URL {
        guard !items.isEmpty else { throw ShortcutActionError.nothingToArchive }
        guard format.isWritable else { throw ArchiveError.readOnlyFormat(format) }
        let options = try writeOptions(for: format, password: password)
        let fileName = archiveName(name, items: items, format: format)
        try Task.checkCancellation()

        try FileManager.default.createDirectory(at: workspace.root, withIntermediateDirectories: true)
        let run = workspace.root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try ExtractHereService.makeStagingFolder(run)
        // Locked before anything goes in: `sweep` leaves a locked folder whatever its age.
        let runLock = OpenedFolderLock(run)
        if runLock == nil { logRunProblem("Cannot lock a Shortcuts run folder; the run goes on unlocked") }
        do {
            let staging = run.appendingPathComponent(ShortcutWorkspace.stagingPrefix + UUID().uuidString,
                                                    isDirectory: true)
            try ExtractHereService.makeStagingFolder(staging)
            let written = try await CompressService(fileSystem: workspace.fileSystem)
                .compress(items, format: format, in: staging, options: options, progress: progress,
                          archiveNames: entryNames(for: items))
            try Task.checkCancellation()
            let archive = try UniquePlacement.place(written, named: fileName, in: run, isDirectory: false,
                                                    fileSystem: workspace.fileSystem)
            // The archive is in place: a staging that won't go (a locked item) is left to the sweep.
            do { try workspace.removeItem(staging) } catch {
                logRunProblem("Cannot remove a finished run's staging", error)
            }
            // The run's age counts from its end: a long write isn't swept for being old.
            do { try FileManager.default.setAttributes([.modificationDate: workspace.now()], ofItemAtPath: run.path) } catch {
                logRunProblem("Cannot date a finished run", error)
            }
            if let runLock { workspace.heldRuns.hold(runLock, endedAt: workspace.now()) }
            return archive
        } catch {
            do { try workspace.removeItem(run) } catch let removal {
                logRunProblem("Cannot remove a failed run", removal)
            }
            withExtendedLifetime(runLock) {}  // Held until the run is gone.
            throw error
        }
    }

    /// The save panel's defaults for `format` (`ArchiveSaveSettings.formatDidChange`, Mac metadata
    /// excluded as `excludesMacMetadataByDefault` says), encrypted with `password` when it isn't empty.
    static func writeOptions(for format: ArchiveFormat, password: String?) throws -> ArchiveWriteOptions {
        var settings = ArchiveSaveSettings(format: format, options: ArchiveWriteOptions(
            excludesMacMetadata: ArchiveSaveSettings.excludesMacMetadataByDefault))
        settings.formatDidChange()
        if let password, !password.isEmpty {
            settings.isEncrypting = true
            guard settings.isEncrypting else { throw ArchiveError.unsupportedEncryption(format) }
            settings.options.password = password
        }
        return settings.options
    }

    /// The name each input takes inside the archive: nil keeps its own name; an input whose name is
    /// taken by an earlier one (ignoring case and Unicode normalization) gets the first free
    /// Finder-style name (`FinderCopyName`: "Text 2.txt", "Text 3.txt"; a folder or an extension-less
    /// name "Folder 2"). A link to a folder counts as a folder; the archive entry is unchanged.
    static func entryNames(for items: [URL]) -> [String?] {
        distinctNames(items.map { item in
            var isDirectory: ObjCBool = false  // Follows a link, unlike the link's own resource values.
            let exists = FileManager.default.fileExists(atPath: item.path, isDirectory: &isDirectory)
            return (name: item.lastPathComponent, isDirectory: exists ? isDirectory.boolValue : item.hasDirectoryPath)
        })
    }

    /// `entryNames(for:)` on names alone. The first input with a name keeps it, and a name any
    /// input has is never given to a repeat ("Text.txt", "Text.txt", "Text 2.txt" give nil, "Text 3.txt", nil).
    /// A repeat's name is kept within `CompressPlan.maxNameBytes` by trimming its stem (whole characters, then
    /// the scalars of one huge character) and, once that is a single scalar, its extension.
    static func distinctNames(_ inputs: [(name: String, isDirectory: Bool)]) -> [String?] {
        func folded(_ name: String) -> String { name.precomposedStringWithCanonicalMapping.lowercased() }
        var taken = Set(inputs.map { folded($0.name) })
        var seen = Set<String>()
        return inputs.map { input -> String? in
            if seen.insert(folded(input.name)).inserted { return nil }
            // A repeat: the app's Finder-style name ("name 2.ext", counting on from a copy number).
            var name = input.name
            while true {
                let candidate = FinderCopyName.next(after: name, isDirectory: input.isDirectory,
                                                    isTaken: { taken.contains(folded($0)) })
                let shorter = shortened(name, isDirectory: input.isDirectory)
                if candidate.utf8.count <= CompressPlan.maxNameBytes || shorter == name {
                    taken.insert(folded(candidate))
                    return candidate
                }
                name = shorter
            }
        }
    }

    /// `name` one step shorter, for a repeat that doesn't fit: the stem loses its last character,
    /// then (a stem of one character, possibly many scalars) its last scalar, then the extension
    /// loses its last character, down to none. Only a name of one scalar is returned unchanged.
    private static func shortened(_ name: String, isDirectory: Bool) -> String {
        let ns = name as NSString
        let ext = isDirectory ? "" : ns.pathExtension
        var stem = ext.isEmpty ? name : ns.deletingPathExtension
        if stem.count > 1 {
            stem = String(stem.dropLast())
        } else if stem.unicodeScalars.count > 1 {
            stem.unicodeScalars.removeLast()
        } else if !ext.isEmpty {
            return stem + (ext.count > 1 ? "." + String(ext.dropLast()) : "")  // l10n-lint: not-plural (file name trimming)
        } else {
            return name
        }
        return stem + (ext.isEmpty ? "" : "." + ext)
    }

    /// The new archive's file name. With no name (or only spaces, dots, separators), as the app's
    /// Compress names it (`CompressPlan`): one item keeps its whole name ("report.pdf.zip",
    /// "Photos.zip"; a lone ".name" gives ".name.zip", as `CompressPlan` and Finder do), several make
    /// "Archive.zip". A typed name gets the format's extension in place
    /// of any archive extension it has (`ArchiveSaveSettings.fileName`: "Backup.tar.gz" → "Backup.zip"),
    /// "/", ":" and NUL become "-" and leading dots go (the file stays visible and in the run), and
    /// it is trimmed to fit a volume (`CompressPlan.uniqueName`).
    static func archiveName(_ name: String?, items: [URL], format: ArchiveFormat) -> String {
        var typed = String((name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            .map { $0 == "/" || $0 == ":" || $0 == "\u{0}" ? "-" : $0 })
        while typed.hasPrefix(".") { typed.removeFirst() }
        typed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        let base: String
        if typed.isEmpty {
            base = items.count == 1 ? (items.first?.lastPathComponent ?? "") : CompressPlan.defaultBase
        } else {
            base = String(ArchiveSaveSettings.fileName(typed, for: format).dropLast(format.fileExtension.count + 1))
        }
        return CompressPlan.uniqueName(base, extension: format.fileExtension, existingNames: [])
    }
}
