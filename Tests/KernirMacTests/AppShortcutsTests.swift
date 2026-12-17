import AppIntents
import Foundation
import Testing
@testable import Kernir

/// The ready-made App Shortcuts: one per action. Not in the shared harness (AppIntents
/// needs the app target).
struct AppShortcutsTests {
    /// False on runtimes whose demangler crashes when Mirror reflects an AppShortcut (see below).
    private static var runtimeCanReflectAppShortcut: Bool {
        if #available(iOS 18, macOS 15, *) { return true }
        return false
    }

    /// Four shortcuts, one for each of the four actions.
    @Test func exposesFourShortcuts() {
        #expect(KernirShortcuts.appShortcuts.count == 4)
    }

    /// Each of the four intents backs exactly one shortcut. AppShortcut exposes no public property for
    /// its intent, so this is best effort: it walks the shortcut's stored values (Mirror) for one of
    /// the four intent types. A shortcut where it finds none is a known issue (the framework's layout
    /// changed), not a failure; one that finds two different intents is a real failure.
    ///
    /// Skipped below iOS 18 / macOS 15: the runtime demangler asserted on Mirror over AppShortcut on
    /// the iOS 17.4 sim (2026-11-27; the test host crashed). Other iOS 17 / macOS 14 runtimes are
    /// assumed alike and skipped too; 18+/15+ assumed fine, 27 verified. `exposesFourShortcuts`
    /// does not use Mirror and runs everywhere.
    @Test(.enabled(if: Self.runtimeCanReflectAppShortcut))
    func eachIntentBacksOneShortcut() {
        let expected: [String] = ["ExtractArchiveIntent", "CreateArchiveIntent",
                                  "ListArchiveContentsIntent", "TestArchiveIntent"]
        func intents(in value: Any, depth: Int = 0) -> [String] {
            let name = String(describing: type(of: value))
            if expected.contains(name) { return [name] }
            guard depth < 6 else { return [] }
            return Mirror(reflecting: value).children.flatMap { intents(in: $0.value, depth: depth + 1) }
        }
        let found = KernirShortcuts.appShortcuts.map { intents(in: $0) }
        // Per shortcut: one where Mirror finds no intent is its own known issue, and does not hide
        // another shortcut's real failure.
        for (index, names) in found.enumerated() {
            if names.isEmpty {
                withKnownIssue("AppShortcut's intent is not visible to Mirror") {
                    Issue.record("no intent found for shortcut \(index)")
                }
            } else {
                #expect(Set(names).count == 1, "shortcut \(index): \(names)")
            }
        }
        let resolved = found.compactMap(\.first)
        #expect(Set(resolved).count == resolved.count, "\(found)")
        #expect(Set(resolved).isSubset(of: expected), "\(found)")
        // The full-set check needs every shortcut resolved (if Mirror resolves none, the known issues above are all this test records).
        if resolved.count == found.count {
            #expect(resolved.sorted() == expected.sorted(), "\(found)")
        }
    }

    /// The ten phrases, exactly: the catalog's keys are these and no others (a phrase in
    /// KernirAppShortcuts.swift without its key, or a stale key, is a missed or dead translation).
    private static let expectedPhrases: Set<String> = [
        "Extract an archive with ${applicationName}",
        "Unzip files with ${applicationName}",
        "Unpack an archive with ${applicationName}",
        "Create an archive with ${applicationName}",
        "Compress files with ${applicationName}",
        "Make a ZIP with ${applicationName}",
        "List archive contents with ${applicationName}",
        "Show what is inside an archive with ${applicationName}",
        "Test an archive with ${applicationName}",
        "Check an archive with ${applicationName}",
    ]

    /// The phrases' catalog: its keys are exactly the ten phrases, and every phrase names the app and
    /// carries a comment. Read from the source tree, so it is skipped where the sources aren't there.
    @Test(.enabled(if: FileManager.default.isReadableFile(atPath: Self.catalogURL.path)))
    func everyPhraseNamesTheApp() throws {
        let data = try Data(contentsOf: Self.catalogURL)
        let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let strings = try #require(root["strings"] as? [String: [String: Any]])
        #expect(Set(strings.keys) == Self.expectedPhrases)
        for (phrase, entry) in strings {
            #expect(phrase.contains("${applicationName}"), "\(phrase)")
            #expect((entry["comment"] as? String)?.isEmpty == false, "\(phrase)")
        }
    }

    /// The compiled catalog in the hosted app's bundle (Contents/Resources/en.lproj/AppShortcuts.strings)
    /// is required and has the same keys: no silent pass when the build left it out.
    @Test func compiledPhrasesMatch() throws {
        let compiled = try #require(Bundle.main.url(forResource: "AppShortcuts", withExtension: "strings",
                                                    subdirectory: nil, localization: "en"),
                                    "no compiled AppShortcuts.strings in the hosted app's en.lproj")
        let table = try #require(NSDictionary(contentsOf: compiled) as? [String: Any])
        #expect(Set(table.keys) == Self.expectedPhrases)
    }

    private static var catalogURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("App/Shared/Intents/AppShortcuts.xcstrings")
    }
}
