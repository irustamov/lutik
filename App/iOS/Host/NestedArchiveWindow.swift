import UIKit

/// "Open in New Window" for a nested archive (#6 S4): its copy opens in a window of its own
/// (`SceneDelegate.openNestedCopyInNewWindow`), full screen over that window's launch view as a
/// nested archive (`ArchiveDocumentViewController.isNestedCopy`). Done brings the launch view back;
/// the copy goes when its document closes or the window goes away.
@MainActor enum NestedArchiveWindow {
    /// Offered on an iPad with multiple windows, iOS 18+ (the launch view the copy opens over);
    /// never on iPhone, where a new window would take this one's place.
    static func isOffered(supportsMultipleScenes: Bool = UIApplication.shared.supportsMultipleScenes,
                          idiom: UIUserInterfaceIdiom = UIDevice.current.userInterfaceIdiom) -> Bool {
        guard #available(iOS 18.0, *) else { return false }
        return supportsMultipleScenes && idiom == .pad
    }
}
