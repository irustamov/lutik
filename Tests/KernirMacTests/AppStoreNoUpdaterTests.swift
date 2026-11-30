import AppKit
import Testing
@testable import Kernir

/// The App Store app (KernirMac, the host of these tests) has no updater (guideline 2.4.5(vii)): no
/// Sparkle.framework, no SU* Info.plist keys, no "Check for Updates…" item and no Updates section in
/// Settings. Only KernirMacDirect (the GitHub DMG) compiles them in (`KERNIR_UPDATES`).
@MainActor
struct AppStoreNoUpdaterTests {
    @Test func noSparkleInTheBundle() throws {
        let frameworks = try #require(Bundle.main.privateFrameworksURL)
        #expect(!FileManager.default.fileExists(atPath: frameworks.appendingPathComponent("Sparkle.framework").path))
        #expect(NSClassFromString("SPUStandardUpdaterController") == nil)
        #expect(NSClassFromString("SPUUpdater") == nil)
    }

    @Test func noSparkleKeysInInfoPlist() {
        let keys = (Bundle.main.infoDictionary ?? [:]).keys.filter { $0.hasPrefix("SU") }
        #expect(keys.isEmpty, "\(keys)")
    }

    @Test func noCheckForUpdatesMenuItem() throws {
        let appMenu = try #require(NSApp.mainMenu?.items.first?.submenu)
        #expect(appMenu.items.contains { $0.action == #selector(AppDelegate.showAbout(_:)) })
        #expect(!appMenu.items.contains { $0.title == "Check for Updates…" })
        #expect(!appMenu.items.contains { $0.action.map(NSStringFromSelector) == "checkForUpdates:" })
    }

    @Test func settingsHaveNoUpdatesSection() {
        let body = String(reflecting: type(of: SettingsView(defaultApp: .shared).body))
        #expect(body.contains("DefaultAppSection"))
        #expect(!body.contains("UpdatesSection"))
    }
}
