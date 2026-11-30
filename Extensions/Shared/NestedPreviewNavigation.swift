import Foundation
import KernirCore

/// A destination of the iOS preview's NavigationStack (#6): `row` of `owner`'s listing (nil for the root). A row's
/// NavigationLink appends it and `NestedPreviewStack.navigate(to:)` opens it; the level keeps it as its `route`, so the
/// pushed value stays in the path unchanged for as long as the level is open.
struct NestedPreviewRoute: Hashable, Sendable {
    let row: ArchiveNode
    let owner: NestedPreviewStack.Level.ID?

    static func open(_ row: ArchiveNode, from owner: NestedPreviewStack.Level.ID?) -> NestedPreviewRoute {
        NestedPreviewRoute(row: row, owner: owner)
    }
}

extension NestedPreviewStack {
    /// The NavigationStack path: the route each open level was pushed with, root first. Reads `pathRevision` too, so
    /// a view that shows the path is re-rendered (and the path re-read) when a set changed nothing.
    var navigationPath: [NestedPreviewRoute] {
        get {
            _ = pathRevision
            return levels.map(\.route)
        }
        set { navigate(to: newValue) }
    }

    /// The route a row of `owner`'s listing (nil for the root) links to; nil, a plain row without a chevron, when it
    /// never opens (drill-in off, not an archive, a folder, or at the depth cap).
    func route(for row: ArchiveNode, from owner: Level.ID?) -> NestedPreviewRoute? {
        opens(row, from: owner) ? .open(row, from: owner) : nil
    }

    /// The route a row of `level`'s listing (nil for the root) links to, by the level's own depth: unlike
    /// `route(for:from:)`, a level that was just popped keeps its links, so its outgoing screen's rows keep their
    /// chevrons (and don't shift) during the pop animation. Its links open nothing (`canOpen` refuses a gone owner).
    func route(for row: ArchiveNode, in level: Level?) -> NestedPreviewRoute? {
        opens(row, atDepth: level?.depth ?? 0) ? .open(row, from: level?.id) : nil
    }

    /// The open level a pushed screen shows: before the screen has seen its level (`seen` nil), the one pushed with
    /// `route`; after, only that same level, nil once it is popped. A row reopened while the pop animates pushes a new
    /// level with an equal route, which the outgoing screen must not show.
    func level(for route: NestedPreviewRoute, seen: Level.ID?) -> Level? {
        if let seen { return levels.first { $0.id == seen } }
        return levels.first { $0.route == route }
    }

    /// Applies a path the NavigationStack set. Levels missing from it are popped (Back, swipe back), each with
    /// `back()`: its extraction is cancelled and its folder deleted. One route right after the kept levels opens its
    /// row, as `open(_:from:)` does (and returns its task, for tests). Anything else past the kept levels (a route
    /// `canOpen` refuses, e.g. a second tap while loading, or more than one route) opens nothing and bumps
    /// `pathRevision`, so the NavigationStack re-reads the path and drops what it pushed.
    @discardableResult
    func navigate(to path: [NestedPreviewRoute]) -> Task<Void, Never>? {
        var kept = 0
        while kept < levels.count, kept < path.count, path[kept] == levels[kept].route {
            kept += 1
        }
        while levels.count > kept { back() }
        guard path.count > kept else { return nil }
        if path.count == kept + 1 {
            let task = open(path[kept].row, from: path[kept].owner)
            // Pushed, loading or already showing why not (a spent budget): the path now ends with this route.
            if levels.count == kept + 1 { return task }
        }
        pathRevision &+= 1
        return nil
    }
}
