import UIKit

// A long press on the list's empty space shows ＋'s Paste in the edit menu, at the finger, as Files does.
// The UIKit list (`ArchiveListController`) begins the long press only off its cells.
//
// The edit menu, not a context menu: a context menu lifts its view, here the list's empty space, as a
// blank platter over a blurred screen. The menu shows from a clear view over the list that takes no
// touch and no drop (`ArchiveEditMenuAnchorView`).

/// The menu a long press on empty space shows, gated as ＋ > Paste: none while ＋ is off (`canAdd`:
/// read-only, locked, busy), else Paste, off unless `canPaste`. ＋ stays on in Select mode, so does this.
/// Paste is the system's paste command, not an action reading the pasteboard: UIKit hands the pasteboard's
/// items to the anchor's `paste(itemProviders:)` (`ArchiveEditMenuAnchor.paste`), with no paste prompt.
@MainActor enum ArchiveEmptySpaceMenu {
    static func menu(for state: ScreenState, into folder: String) -> UIMenu? {
        guard state.canAdd else { return nil }
        let paste = UICommand(title: String(localized: "Paste"), image: UIImage(systemName: "doc.on.clipboard"),
                              action: #selector(UIResponderStandardEditActions.paste(_:)),
                              attributes: state.canPaste ? [] : .disabled)
        return UIMenu(children: [paste])
    }
}

/// Shows an edit menu from the anchor view at a point in it.
@MainActor final class ArchiveEditMenuAnchor: NSObject, @preconcurrency UIEditMenuInteractionDelegate {
    private weak var view: UIView?
    private var interaction: UIEditMenuInteraction?
    private var menu: UIMenu?
    /// The shown menu's Paste, given the items UIKit hands the anchor view.
    private(set) var paste: (@MainActor ([NSItemProvider]) -> Void)?

    func attach(to view: UIView) {
        guard self.view !== view else { return }
        if let interaction { self.view?.removeInteraction(interaction) }
        let interaction = UIEditMenuInteraction(delegate: self)
        view.addInteraction(interaction)
        self.view = view
        self.interaction = interaction
    }

    /// No menu (＋ off), or the view off screen: nothing.
    func present(_ menu: UIMenu?, at point: CGPoint, paste: @escaping @MainActor ([NSItemProvider]) -> Void) {
        guard let menu, let view, view.window != nil, let interaction else { return }
        self.menu = menu
        self.paste = paste
        interaction.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: point))
    }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration,
                             suggestedActions: [UIMenuElement]) -> UIMenu? {
        menu
    }
}

/// The edit menu's view, over the UIKit list (`ArchiveListController`): clear, and never the view a touch
/// or a drop lands on. The menu's Paste lands here when the edit menu sends it from this view; else ⌘V's
/// responder (`ArchiveNavigationController`) further up takes it, into the same folder on screen.
final class ArchiveEditMenuAnchorView: UIView {
    weak var anchor: ArchiveEditMenuAnchor?

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(UIResponderStandardEditActions.paste(_:)) { return anchor?.paste != nil }
        return super.canPerformAction(action, withSender: sender)
    }

    override func paste(itemProviders: [NSItemProvider]) {
        anchor?.paste?(itemProviders)
    }
}
