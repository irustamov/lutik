import UIKit
import QuickLook
import SwiftUI

/// Files-app Quick Look preview for archives: lists the archive as an outline.
final class PreviewViewController: UIViewController, QLPreviewingController {
    /// Extracts inner archives for drill-in (#6): the engine's capped extraction. nil turns drill-in off (no row
    /// opens, the plain listing), for tests.
    var extractor: (any InnerArchiveExtracting)? = PreviewEntryExtractor()

    /// The preview's levels; their temporary folders go away with the controller.
    private(set) var stack: NestedPreviewStack?

    func preparePreviewOfFile(at url: URL) async throws {
        let content = try await PreviewLoader.load(url)
        let stack = NestedPreviewStack(rootURL: url, rootContent: content, extractor: extractor)
        self.stack = stack
        let host = UIHostingController(rootView: ArchivePreviewView(stack: stack))
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        host.didMove(toParent: self)
    }
}
