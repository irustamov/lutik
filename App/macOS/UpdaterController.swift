#if KERNIR_UPDATES
import AppKit
import Observation
import Sparkle

/// What Settings > Updates turns on and off: Sparkle's updater, or a test's stand-in.
@MainActor
protocol AutomaticUpdateChecks: AnyObject {
    var automaticallyChecksForUpdates: Bool { get set }
}

extension SPUUpdater: AutomaticUpdateChecks {}

/// Sparkle 2's standard updater, in the GitHub (Developer ID) build only: target KernirMacDirect
/// compiles this with `KERNIR_UPDATES`; the App Store app has no updater (guideline 2.4.5(vii)).
/// The Info.plist keys (project.yml) set the feed (lutik.io), the daily check and no system profile;
/// nothing installs without the user's click. Started once, at launch (`startAtLaunch`; not for a
/// Service-only launch) or at the first "Check for Updates…", never in Debug builds or a test host
/// (`mayStart`); the menu item is sent here (`enablesCheckItem`), and Settings > Updates binds its
/// toggle to `automaticallyChecksForUpdates`.
@MainActor
@Observable
final class UpdaterController: NSObject, NSMenuItemValidation {
    static let shared = UpdaterController()

    @ObservationIgnored private let standard: SPUStandardUpdaterController
    @ObservationIgnored private let checks: any AutomaticUpdateChecks
    @ObservationIgnored private(set) var isStarted = false

    /// The daily background check, on by default (no first-launch prompt: the toggle is the opt-out).
    /// Read from and written to the updater each time, never a copy: Sparkle keeps the setting.
    var automaticallyChecksForUpdates: Bool {
        get {
            access(keyPath: \.automaticallyChecksForUpdates)
            return checks.automaticallyChecksForUpdates
        }
        set {
            withMutation(keyPath: \.automaticallyChecksForUpdates) { checks.automaticallyChecksForUpdates = newValue }
        }
    }

    /// `checks` stands in for the updater's setting in tests.
    init(checks: (any AutomaticUpdateChecks)? = nil) {
        standard = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil)
        let checks = checks ?? standard.updater
        self.checks = checks
        super.init()
    }

    /// False until the updater has started, and while a check or an update is in progress.
    var canCheckForUpdates: Bool { standard.updater.canCheckForUpdates }

    /// Starts the updater, once, when launch has finished (`AppDelegate` calls it then and at each
    /// change of `flag`): not while the launch is only a Finder Service's (`startsUpdater`), never
    /// in a test host (`hostedByTests`), which must not reach lutik.io, and never in a Debug build.
    func startAtLaunch(_ flag: ServicesLaunchFlag, hostedByTests: Bool = PreviewLeftoverSweeper.isHostedByTests) {
        guard Self.startsUpdater(after: flag) else { return }
        start(hostedByTests: hostedByTests)
    }

    /// Starts the updater unless it has started already or this build or process may not start it.
    private func start(hostedByTests: Bool) {
        guard !isStarted, Self.mayStart(hostedByTests: hostedByTests) else { return }
        isStarted = true
        standard.startUpdater()
    }

    /// Whether the updater may ever start here: never in a Debug build or a test host.
    nonisolated static func mayStart(hostedByTests: Bool) -> Bool {
        #if DEBUG
        return false
        #else
        return !hostedByTests
        #endif
    }

    /// A launch only to run a Service (the app quits after its job, `ServicesJobQueue.shouldQuit`)
    /// doesn't start the updater: it starts once the user uses the app (`ServicesLaunchFlag`).
    /// A launch to open a file counts as use as soon as its request arrives.
    nonisolated static func startsUpdater(after flag: ServicesLaunchFlag) -> Bool {
        !flag.launchedForServicesOnly || flag.userActivated
    }

    /// Lutik > Check for Updates…: Sparkle's own window, with progress and the result. After a
    /// Service-only launch the updater hasn't started yet: choosing the item starts it first.
    @objc func checkForUpdates(_ sender: Any?) {
        start(hostedByTests: PreviewLeftoverSweeper.isHostedByTests)
        guard isStarted else { return }
        standard.checkForUpdates(sender)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard menuItem.action == #selector(checkForUpdates(_:)) else { return true }
        return Self.enablesCheckItem(isStarted: isStarted, canCheck: canCheckForUpdates,
                                     mayStart: Self.mayStart(hostedByTests: PreviewLeftoverSweeper.isHostedByTests))
    }

    /// "Check for Updates…" is enabled while Sparkle can check once the updater has started, and
    /// before that wherever choosing the item may start it (`checkForUpdates`).
    nonisolated static func enablesCheckItem(isStarted: Bool, canCheck: Bool, mayStart: Bool) -> Bool {
        isStarted ? canCheck : mayStart
    }
}
#endif
