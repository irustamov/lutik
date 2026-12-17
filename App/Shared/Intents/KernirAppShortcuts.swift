import AppIntents

/// The ready-made App Shortcuts: one per action, so they show in the
/// Shortcuts app, Spotlight and Siri without building anything.
///
/// Every phrase carries `\(.applicationName)`; the phrases' translations live in
/// AppShortcuts.xcstrings (Apple's fixed name), keyed "... ${applicationName}". Literals only:
/// AppIntents reads phrases, titles and symbols at build time (Metadata.appintents).
///
/// Phrases hold no parameters: Apple allows only `.applicationName` and AppEntity/AppEnum
/// parameters in them, and each action's required parameter is a file (`IntentFile`), which can't
/// be spoken. So Siri and Spotlight run the shortcut and Shortcuts asks for the file (or the
/// files) first. Create Archive's Format has a default (ZIP) and isn't in a phrase.
struct KernirShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: ExtractArchiveIntent(),
            phrases: [
                "Extract an archive with \(.applicationName)",
                "Unzip files with \(.applicationName)",
                "Unpack an archive with \(.applicationName)",
            ],
            shortTitle: LocalizedStringResource("Extract Archive", table: "Intents"),
            systemImageName: "arrow.down.doc")
        AppShortcut(
            intent: CreateArchiveIntent(),
            phrases: [
                "Create an archive with \(.applicationName)",
                "Compress files with \(.applicationName)",
                "Make a ZIP with \(.applicationName)",
            ],
            shortTitle: LocalizedStringResource("Create Archive", table: "Intents"),
            systemImageName: "doc.zipper")
        AppShortcut(
            intent: ListArchiveContentsIntent(),
            phrases: [
                "List archive contents with \(.applicationName)",
                "Show what is inside an archive with \(.applicationName)",
            ],
            shortTitle: LocalizedStringResource("List Archive Contents", table: "Intents"),
            systemImageName: "list.bullet")
        AppShortcut(
            intent: TestArchiveIntent(),
            phrases: [
                "Test an archive with \(.applicationName)",
                "Check an archive with \(.applicationName)",
            ],
            shortTitle: LocalizedStringResource("Test Archive", table: "Intents"),
            systemImageName: "checkmark.seal")
    }
}
