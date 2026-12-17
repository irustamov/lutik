#if DEBUG
import AppIntents
import Foundation

/// DEBUG-only spike: does a folder chosen in Shortcuts on macOS give the
/// sandboxed app write access? Not an App Shortcut (no phrases in KernirAppShortcuts), not shipped
/// (the whole file is `#if DEBUG`). It tries every write Extract would need and returns the outcomes
/// as plain text, one `key: value` per line (see `ProbeFolder.run`).
///
/// Strings use table "DebugProbe", which has no catalog file: DEBUG-only text stays out of the shipped
/// catalogs and out of the default Localizable table (the lookup misses and shows the English
/// literal). check-catalogs.py's code-key check is told so by the not-a-key markers.
struct ProbeFolderIntent: AppIntent {
    static let title: LocalizedStringResource = LocalizedStringResource("Probe Folder", table: "DebugProbe") // l10n-lint: not-a-key — DEBUG-only, no catalog
    static let openAppWhenRun: Bool = false

    // Literals (AppIntents reads them at build time). "public.folder" is what a Shortcuts folder
    // variable (Get Folder / Select Folder) carries.
    @Parameter(title: LocalizedStringResource("Folder", table: "DebugProbe"), // l10n-lint: not-a-key — DEBUG-only, no catalog
               supportedTypeIdentifiers: ["public.folder"])
    var folder: IntentFile

    static var parameterSummary: some ParameterSummary {
        Summary("Probe \(\.$folder)", table: "DebugProbe") // l10n-lint: not-a-key — DEBUG-only, no catalog
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let entries = ProbeFolder.run(folder)
        return .result(value: ProbeFolderReport.format(entries),
                       dialog: IntentDialog(LocalizedStringResource(stringLiteral: ProbeFolderReport.headline(entries))))
    }
}

/// The probe itself: every step runs even if an earlier one failed, except write/delete inside a
/// subfolder that could not be created ("skipped"). Deletes run whenever something was left to delete.
enum ProbeFolder {
    static func run(_ file: IntentFile) -> [(key: String, value: String)] {
        let fm = FileManager.default
        var out: [(key: String, value: String)] = []
        func add(_ key: String, _ value: String) { out.append((key, value)) }

        let url = file.fileURL
        add("fileURL", url?.path ?? "nil")
        add("filename", file.filename)
        guard let url else {
            add("data.count", String(file.data.count))
            add("result", "no fileURL: nothing to probe")
            return out
        }
        // Scope first: every read below should see what a scoped URL allows.
        let started = url.startAccessingSecurityScopedResource()
        defer { if started { url.stopAccessingSecurityScopedResource() } }
        add("startAccessing", String(started))
        add("inTempOrCopy", String(ProbeFolderReport.isInTempOrCopy(
            path: url.path, tempDirectory: NSTemporaryDirectory(), containerDirectory: ProbeFolderReport.containerRoot())))
        do {
            let isDirectory = try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory
            add("isDirectory", isDirectory.map { String($0) } ?? "nil")
        } catch {
            add("isDirectory", ProbeFolderReport.describe(error))
        }
        add("isWritableFile", String(fm.isWritableFile(atPath: url.path)))

        let id = UUID().uuidString
        let payload = Data("lutik probe".utf8)
        // Subfolder: mkdir, write inside, delete.
        let sub = url.appendingPathComponent(".lutik-probe-\(id)", isDirectory: true)
        let made = attempt { try fm.createDirectory(at: sub, withIntermediateDirectories: false) }
        add("mkdir", made)
        if made == "ok" {
            add("write", attempt { try payload.write(to: sub.appendingPathComponent("probe.txt")) })
        } else {
            add("write", "skipped")
        }
        // Remove whatever exists, also after a failed mkdir or write (a partial result).
        if fm.fileExists(atPath: sub.path) {
            add("delete", attempt { try fm.removeItem(at: sub) })
        } else {
            add("delete", "skipped")
        }
        // Top level, where Extract would move its items.
        let top = url.appendingPathComponent(".lutik-probe-top-\(id)")
        let wrote = attempt { try payload.write(to: top) }
        add("writeTop", wrote)
        // Also after a failed write: a partial file may be left.
        add("deleteTop", fm.fileExists(atPath: top.path) ? attempt { try fm.removeItem(at: top) } : "skipped")
        return out
    }

    /// "ok", or the error's domain, code and description.
    private static func attempt(_ body: () throws -> Void) -> String {
        do { try body(); return "ok" } catch { return ProbeFolderReport.describe(error) }
    }
}

/// The pure part of the probe (tested in ProbeFolderIntentTests).
enum ProbeFolderReport {
    /// `key: value` per line.
    static func format(_ entries: [(key: String, value: String)]) -> String {
        entries.map { "\($0.key): \($0.value)" }.joined(separator: "\n")
    }

    /// "Probe Folder: mkdir ok, writeTop failed" (a step that did not run says "skipped").
    static func headline(_ entries: [(key: String, value: String)]) -> String {
        func status(_ key: String) -> String {
            guard let value = entries.first(where: { $0.key == key })?.value else { return "n/a" }
            return value == "ok" || value == "skipped" ? value : "failed"
        }
        return "Probe Folder: mkdir \(status("mkdir")), writeTop \(status("writeTop"))"
    }

    static func describe(_ error: Error) -> String {
        let ns = error as NSError
        return "\(ns.domain) \(ns.code): \(ns.localizedDescription)"
    }

    /// The app container's root when sandboxed (the home directory is the container then), else nil:
    /// unsandboxed, the home directory would match every path under it.
    static func containerRoot() -> String? {
        let home = NSHomeDirectory()
        return home.contains("/Library/Containers/") ? home : nil
    }

    /// Whether `path` looks like a temporary or copied location rather than the user's own folder
    /// (Shortcuts hands over a copy, so writes there never reach the original). The rule: the path
    /// lies under `tempDirectory` (NSTemporaryDirectory()), under `containerDirectory` (the app
    /// container), under /var/folders or /tmp (also as /private/var/folders, /private/tmp), or one
    /// of its components is exactly "TemporaryItems" or "Caches". "/private" before var, tmp or etc
    /// is ignored when comparing.
    static func isInTempOrCopy(path: String, tempDirectory: String, containerDirectory: String?) -> Bool {
        func normal(_ p: String) -> String {
            var s = (p as NSString).standardizingPath
            for prefix in ["/private/var", "/private/tmp", "/private/etc"] where s == prefix || s.hasPrefix(prefix + "/") {
                s = String(s.dropFirst("/private".count))
            }
            return s
        }
        func isUnder(_ p: String, _ root: String) -> Bool { !root.isEmpty && (p == root || p.hasPrefix(root + "/")) }
        let p = normal(path)
        var roots = [normal(tempDirectory), "/var/folders", "/tmp"]
        if let containerDirectory { roots.append(normal(containerDirectory)) }
        if roots.contains(where: { isUnder(p, $0) }) { return true }
        return p.split(separator: "/").contains { $0 == "TemporaryItems" || $0 == "Caches" }
    }
}
#endif
