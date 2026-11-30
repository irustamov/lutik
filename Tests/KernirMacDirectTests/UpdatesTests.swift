import AppKit
import Observation
import os
import SwiftUI
import Testing
@testable import Kernir

#if DEBUG
private let isDebugBuild = true
#else
private let isDebugBuild = false
#endif

/// The GitHub (Developer ID) build, hosted in KernirMacDirect's Lutik.app: Sparkle is in, with the
/// Info.plist keys the GitHub build ships with, the
/// "Check for Updates…" item under About and the Updates section in Settings. The test host never
/// starts the updater (`UpdaterController.startAtLaunch`), so no test reaches lutik.io.
@MainActor
struct UpdatesTests {
    private static var info: [String: Any] { Bundle.main.infoDictionary ?? [:] }

    @Test func sparkleIsEmbeddedAndLoaded() throws {
        let frameworks = try #require(Bundle.main.privateFrameworksURL)
        #expect(FileManager.default.fileExists(atPath: frameworks.appendingPathComponent("Sparkle.framework").path))
        #expect(NSClassFromString("SPUStandardUpdaterController") != nil)
    }

    @Test func infoPlistCarriesTheUpdaterKeys() throws {
        let info = Self.info
        #expect(info["SUFeedURL"] as? String == "https://lutik.io/appcast.xml")
        let key = try #require(info["SUPublicEDKey"] as? String)
        #expect(Data(base64Encoded: key)?.count == 32)
        #expect((info["SUScheduledCheckInterval"] as? NSNumber)?.intValue == 86400)
        #expect(info["SUEnableAutomaticChecks"] as? Bool == true)
        #expect(info["SUAutomaticallyUpdate"] as? Bool == false)
        // No "Automatically download and install" checkbox in Sparkle's alert: Settings has no way back from it.
        #expect(info["SUAllowsAutomaticUpdates"] as? Bool == false)
        #expect(info["SUEnableSystemProfiling"] as? Bool == false)
        #expect(info["SUEnableInstallerLauncherService"] as? Bool == true)
        #expect(info["SUEnableDownloaderService"] as? Bool == true)
    }

    /// The test host must never check lutik.io: the updater exists but isn't started, so it can't check.
    @Test func updaterExistsButTheTestHostNeverStartsIt() {
        #expect(PreviewLeftoverSweeper.isHostedByTests)
        #expect(!UpdaterController.shared.isStarted)
        #expect(!UpdaterController.shared.canCheckForUpdates)
    }

    /// Lutik > Check for Updates… right under About, sent to the updater, which enables it only while
    /// Sparkle can check (not here: the test host's updater isn't started).
    @Test func checkForUpdatesSitsUnderAbout() throws {
        let appMenu = try #require(NSApp.mainMenu?.items.first?.submenu)
        let about = try #require(appMenu.items.firstIndex { $0.action == #selector(AppDelegate.showAbout(_:)) })
        let item = try #require(appMenu.items.dropFirst(about + 1).first)
        #expect(item.title == "Check for Updates…")
        #expect(item.action == #selector(UpdaterController.checkForUpdates(_:)))
        #expect(item.target === UpdaterController.shared)
        #expect(item.keyEquivalent.isEmpty)
        #expect(UpdaterController.shared.validateMenuItem(item) == UpdaterController.shared.canCheckForUpdates)
        #expect(!UpdaterController.shared.validateMenuItem(item))
    }

    /// After a Service-only launch the updater waits for the user (`startsUpdater`), and Sparkle
    /// can't check before it starts: "Check for Updates…" stays enabled meanwhile, in a build that
    /// may start the updater, and choosing it starts the updater, then checks. Once started,
    /// Sparkle's `canCheckForUpdates` decides. Checked on the rule alone: no test starts Sparkle.
    @Test func checkItemIsEnabledBeforeTheUpdaterStarts() {
        #expect(UpdaterController.enablesCheckItem(isStarted: false, canCheck: false, mayStart: true))
        #expect(!UpdaterController.enablesCheckItem(isStarted: false, canCheck: false, mayStart: false))
        #expect(UpdaterController.enablesCheckItem(isStarted: true, canCheck: true, mayStart: true))
        #expect(!UpdaterController.enablesCheckItem(isStarted: true, canCheck: false, mayStart: true))
        // A test host never may, whatever the build.
        #expect(!UpdaterController.mayStart(hostedByTests: true))
        #expect(UpdaterController.mayStart(hostedByTests: false) == !isDebugBuild)
    }

    @Test func settingsShowTheUpdatesSection() {
        let body = String(reflecting: type(of: SettingsView(defaultApp: .shared).body))
        #expect(body.contains("UpdatesSection"))
    }

    /// The Settings toggle reads and writes the updater's `automaticallyChecksForUpdates` (a stand-in
    /// here, so the host's defaults stay untouched): the section's binding writes through to it. That
    /// the section's Toggle shows this setting is `settingsToggleShowsTheSetting`'s check.
    @Test func toggleIsBoundToAutomaticChecks() {
        let checks = FakeChecks(automaticallyChecksForUpdates: true)
        let controller = UpdaterController(checks: checks)
        #expect(controller.automaticallyChecksForUpdates)
        controller.automaticallyChecksForUpdates = false
        #expect(!checks.automaticallyChecksForUpdates)
        controller.automaticallyChecksForUpdates = true
        #expect(checks.automaticallyChecksForUpdates)
        let view = UpdatesSection(updater: controller)
        let binding = view.$updater.automaticallyChecksForUpdates
        binding.wrappedValue = false
        #expect(!checks.automaticallyChecksForUpdates)
        checks.automaticallyChecksForUpdates = true
        #expect(binding.wrappedValue)
        let section = String(reflecting: type(of: view.body))
        #expect(section.contains("Toggle"))
    }

    /// The setting lives in the updater, never in a copy: the controller reads it through every
    /// time, so a read after Sparkle changed it itself sees the new value. Observers (the Settings
    /// toggle) hear only changes made through the controller: Sparkle's own writes don't notify them
    /// and show at the view's next read.
    @Test func automaticChecksNeverGoStale() {
        let checks = FakeChecks(automaticallyChecksForUpdates: true)
        let controller = UpdaterController(checks: checks)
        checks.automaticallyChecksForUpdates = false
        #expect(!controller.automaticallyChecksForUpdates)
        checks.automaticallyChecksForUpdates = true
        #expect(controller.automaticallyChecksForUpdates)
        let changed = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking { _ = controller.automaticallyChecksForUpdates } onChange: { changed.withLock { $0 = true } }
        controller.automaticallyChecksForUpdates = false
        #expect(changed.withLock { $0 })
        #expect(!checks.automaticallyChecksForUpdates)
    }

    /// Settings > Updates' Toggle itself shows the updater's setting: its state (SwiftUI's private
    /// `ToggleState` binding, read by reflection: in the test host an NSHostingView builds no
    /// accessibility tree to press the toggle through) follows changes made through the controller.
    /// Its writes go through the same `$updater` binding (`toggleIsBoundToAutomaticChecks`).
    /// This relies on SwiftUI internals (the `_toggleState` and `_value` property names): if an SDK
    /// renames them, replace this test with another check of the Toggle's state; don't loosen it.
    @Test func settingsToggleShowsTheSetting() throws {
        let checks = FakeChecks(automaticallyChecksForUpdates: true)
        let controller = UpdaterController(checks: checks)
        let shown = { () throws -> String in
            let state = try #require(Self.child("_toggleState", in: UpdatesSection(updater: controller).body))
            return String(describing: try #require(Self.child("_value", in: state)))
        }
        let on = try shown()
        controller.automaticallyChecksForUpdates = false
        let off = try shown()
        #expect(on != off)
        checks.automaticallyChecksForUpdates = true
        #expect(try shown() == on)
    }

    /// The first stored property named `label` in `value`, searched depth-first.
    private static func child(_ label: String, in value: Any, depth: Int = 0) -> Any? {
        guard depth < 12 else { return nil }
        for child in Mirror(reflecting: value).children {
            if child.label == label { return child.value }
            if let found = Self.child(label, in: child.value, depth: depth + 1) { return found }
        }
        return nil
    }

    /// Never in a Debug build (KernirMacDirectTests run Debug): even outside a test host, at a usual
    /// launch or from "Check for Updates…", the updater stays stopped, so a developer's Debug runs
    /// don't check lutik.io. A Release build would start it, so the test runs in Debug only.
    @Test(.enabled(if: isDebugBuild, "Release builds start the updater"))
    func debugBuildsNeverStartTheUpdater() {
        #expect(!UpdaterController.mayStart(hostedByTests: false))
        let controller = UpdaterController(checks: FakeChecks(automaticallyChecksForUpdates: true))
        var flag = ServicesLaunchFlag()
        flag.finishLaunching(isDefault: true)
        controller.startAtLaunch(flag, hostedByTests: false)
        #expect(!controller.isStarted)
        #expect(!controller.canCheckForUpdates)
        controller.checkForUpdates(nil)
        #expect(!controller.isStarted)
    }

    /// A launch only to run a Finder Service doesn't start the updater; the user using the app (a
    /// window, an open request, a menu action, a Dock click) does, and so does a usual launch.
    @Test func serviceOnlyLaunchesDontStartTheUpdater() {
        var services = ServicesLaunchFlag()
        services.finishLaunching(isDefault: false)
        #expect(!UpdaterController.startsUpdater(after: services))
        services.noteOpened()
        #expect(UpdaterController.startsUpdater(after: services))
        var usual = ServicesLaunchFlag()
        usual.finishLaunching(isDefault: true)
        #expect(UpdaterController.startsUpdater(after: usual))
    }

    @Test func privacyLineIsTheOwnersText() {
        #expect(UpdatesSection.privacyLine == "Checks lutik.io once a day for a new version and sends only the app version. Updates download from GitHub.")
    }

    /// The bundle's principal class (KernirMacTests' Support/TestBundleSetup.swift, shared) turns
    /// window frame autosaving off before any test runs: no frames in the app's real defaults.
    @Test func hostedTestsNeverAutosaveWindowFrames() throws {
        let principal = try #require(Bundle(for: TestBundleSetup.self).principalClass)
        #expect(NSStringFromClass(principal) == "KernirMacTestsSetup")
        #expect(ArchiveWindowController.frameAutosaveName == nil)
        #expect(PreviewWindowController.frameAutosaveName == nil)
    }

    /// The GitHub build embeds Sparkle, so its credits keep Sparkle's notice.
    @Test func creditsKeepTheSparkleNotice() {
        #expect(AboutCredits.make().string.contains("Sparkle (GitHub build only)"))
    }
}

@MainActor
private final class FakeChecks: AutomaticUpdateChecks {
    var automaticallyChecksForUpdates: Bool
    init(automaticallyChecksForUpdates: Bool) { self.automaticallyChecksForUpdates = automaticallyChecksForUpdates }
}
