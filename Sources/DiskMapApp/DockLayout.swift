import SwiftUI

/// One pane: a view of the scan that can be put wherever the user wants it.
///
/// The seven were two closed sets — pick one picture, pick one table — and the
/// point of a dock is that they stop being alternatives. A pane is a *kind*
/// rather than an instance because every one of these is a view of the same
/// map state; two treemaps would be the same treemap twice.
enum PaneKind: String, Codable, CaseIterable, Identifiable {
    case treemap, sunburst, icicle
    case contents, largest, types, copies

    var id: String { rawValue }

    /// Pictures and tables. Only used to put a newly added pane somewhere
    /// sensible: a table joins the tables.
    var isPicture: Bool {
        switch self {
        case .treemap, .sunburst, .icicle: true
        default: false
        }
    }

    init(_ visualization: Visualization) {
        switch visualization {
        case .treemap: self = .treemap
        case .sunburst: self = .sunburst
        case .icicle: self = .icicle
        }
    }

    init(_ panel: PanelMode) {
        switch panel {
        case .contents: self = .contents
        case .largest: self = .largest
        case .types: self = .types
        case .duplicates: self = .copies
        }
    }

    /// The picture this pane draws, for the three that draw one.
    var visualization: Visualization? {
        switch self {
        case .treemap: .treemap; case .sunburst: .sunburst; case .icicle: .icicle
        default: nil
        }
    }

    /// The table this pane shows, for the four that show one.
    var panel: PanelMode? {
        switch self {
        case .contents: .contents; case .largest: .largest
        case .types: .types;       case .copies: .duplicates
        default: nil
        }
    }

    /// Borrowed from whichever of the two it is, rather than restated here: a
    /// pane that is called one thing in a menu and another on its own tab is
    /// two things as far as the reader is concerned.
    var key: L10n.K { visualization?.key ?? panel?.key ?? .panelContents }

    var icon: String {
        if let visualization { return visualization.symbol }
        switch self {
        case .contents: return "list.bullet.indent"
        case .largest: return "arrow.up.right.square"
        case .types: return "chart.bar"
        default: return "doc.on.doc"
        }
    }
}

enum DockAxis: String, Codable { case horizontal, vertical }

/// Where a dragged pane lands on the pane it is dropped onto: an edge splits,
/// the middle joins that pane's tabs.
enum DockEdge: String, Codable, CaseIterable {
    case leading, trailing, top, bottom

    var axis: DockAxis { self == .leading || self == .trailing ? .horizontal : .vertical }
    /// Whether the dropped pane becomes the first child of the new split.
    var takesFirstPlace: Bool { self == .leading || self == .top }
}

/// A layout tree: either a group of panes sharing one rectangle as tabs, or a
/// rectangle divided in two.
///
/// Indirect because a split holds two more of these. Codable so a layout the
/// user built survives quitting the app — a layout you have to rebuild every
/// morning is a layout nobody builds.
indirect enum DockNode<Item: DockItem>: Codable, Equatable, Identifiable {
    case leaf(id: UUID, panes: [Item], active: Item)
    case split(id: UUID, axis: DockAxis, ratio: Double, first: DockNode, second: DockNode)

    var id: UUID {
        switch self {
        case .leaf(let id, _, _): id
        case .split(let id, _, _, _, _): id
        }
    }

    static func leaf(_ panes: [Item]) -> DockNode {
        .leaf(id: UUID(), panes: panes, active: panes[0])
    }

    var panes: [Item] {
        switch self {
        case .leaf(_, let panes, _): panes
        case .split(_, _, _, let first, let second): first.panes + second.panes
        }
    }
}

/// What the map's area is divided into, and every operation that can change it.
///
/// Kept apart from the views that draw it because the algebra is where the
/// mistakes live: removing the last pane of a group has to collapse the split
/// that held it, a pane must exist in exactly one place, and a ratio dragged
/// past the end has to stop rather than make a rectangle of zero width. All of
/// that is testable without drawing anything, and none of it is testable once
/// it is tangled up in a drag gesture.
struct DockLayout<Item: DockItem>: Codable, Equatable {
    private(set) var root: DockNode<Item>

    /// The arrangement this kind of item opens with, before the user has
    /// moved anything. Each kind decides its own, because the sensible first
    /// screen for three pictures and four tables is not the sensible first
    /// screen for a window full of tools.
    static var standard: DockLayout { DockLayout(root: Item.standardLayout) }

    init(root: DockNode<Item>) { self.root = root }

    // MARK: - Reading it

    var panes: [Item] { root.panes }
    func contains(_ kind: Item) -> Bool { panes.contains(kind) }
    var missing: [Item] { Item.allCases.filter { !contains($0) } }

    /// Every group, in the order they appear. The drag machinery needs these to
    /// know what it can be dropped on.
    var leaves: [(id: UUID, panes: [Item], active: Item)] {
        var out: [(UUID, [Item], Item)] = []
        func walk(_ node: DockNode<Item>) {
            switch node {
            case .leaf(let id, let panes, let active): out.append((id, panes, active))
            case .split(_, _, _, let a, let b): walk(a); walk(b)
            }
        }
        walk(root)
        return out.map { (id: $0.0, panes: $0.1, active: $0.2) }
    }

    func leafHolding(_ kind: Item) -> UUID? {
        leaves.first { $0.panes.contains(kind) }?.id
    }

    // MARK: - Changing it

    /// Brings a pane forward within its group.
    mutating func activate(_ kind: Item) {
        root = Self.map(root) { node in
            guard case .leaf(let id, let panes, _) = node, panes.contains(kind) else { return node }
            return .leaf(id: id, panes: panes, active: kind)
        }
    }

    /// Adds a pane that is not on screen, next to its own kind: a table joins
    /// the tables. Falling back to the first group rather than refusing, since
    /// a menu item that does nothing is worse than one that puts it somewhere.
    mutating func add(_ kind: Item) {
        guard !contains(kind) else { return activate(kind) }
        let host = leaves.first { $0.panes.contains { $0.affinity == kind.affinity } }
            ?? leaves.first
        guard let host else { return }
        insert(kind, into: host.id, edge: nil)
    }

    /// Puts a pane into a group as another tab, or splits that group in two.
    ///
    /// A pane already on screen is brought forward rather than added a second
    /// time. One place per pane is the invariant every other operation here
    /// relies on, and there is a path that breaks it: dropping onto a group
    /// that has since disappeared, in a layout small enough that removing the
    /// dragged pane empties it, falls back to the standard arrangement — which
    /// already holds that pane.
    ///
    /// `index` is where among the group's tabs it goes, for a drop onto the
    /// tab strip itself; nil puts it last. Out of range is clamped rather than
    /// refused, since the strip can change between the drag and the drop.
    mutating func insert(_ kind: Item, into leafID: UUID, edge: DockEdge?, at index: Int? = nil) {
        guard !contains(kind) else { return activate(kind) }
        root = Self.map(root) { node in
            guard case .leaf(let id, let panes, let active) = node, id == leafID else { return node }
            guard let edge else {
                var joined = panes
                joined.insert(kind, at: min(max(0, index ?? panes.count), panes.count))
                return .leaf(id: id, panes: joined, active: kind)
            }
            let existing = DockNode<Item>.leaf(id: id, panes: panes, active: active)
            let fresh = DockNode<Item>.leaf([kind])
            return .split(id: UUID(), axis: edge.axis, ratio: 0.5,
                          first: edge.takesFirstPlace ? fresh : existing,
                          second: edge.takesFirstPlace ? existing : fresh)
        }
    }

    /// Takes a pane off the screen. A group left with nothing in it goes with
    /// it, and so does the split that held the two of them — otherwise the
    /// layout keeps a divider with an empty rectangle behind it.
    mutating func remove(_ kind: Item) {
        // Some items are the screen rather than something on it — the map is
        // the scan, and a window with nothing in it is not a layout anyone
        // asked for. They can be moved anywhere and not taken away.
        guard kind.isClosable else { return }
        detach(kind)
    }

    /// Takes a pane out of the layout without asking whether it may be closed.
    private mutating func detach(_ kind: Item) {
        root = Self.prune(Self.map(root) { node in
            guard case .leaf(let id, let panes, let active) = node,
                  panes.contains(kind) else { return node }
            let left = panes.filter { $0 != kind }
            guard !left.isEmpty else { return .leaf(id: id, panes: [], active: active) }
            return .leaf(id: id, panes: left, active: active == kind ? left[0] : active)
        }) ?? Self.standard.root
    }

    /// Drags a pane somewhere else. Removing first means a pane is never in two
    /// places, which is the invariant that makes every other operation simple.
    ///
    /// `index` counts the group's tabs *without* the one being dragged, so the
    /// same number means the same gap whether the pane came from this group or
    /// from another.
    mutating func move(_ kind: Item, to leafID: UUID, edge: DockEdge?, at index: Int? = nil) {
        // Dropping a lone pane back onto its own group would take the group
        // away and put it back somewhere else, which is a lot of movement for
        // a gesture that meant nothing.
        if let source = leafHolding(kind), source == leafID,
           leaves.first(where: { $0.id == leafID })?.panes.count == 1 { return }
        // Dropped back among its own tabs, on the body of the pane rather than
        // on the strip: it stays where it was instead of jumping to the end.
        if edge == nil, index == nil, leafHolding(kind) == leafID { return activate(kind) }
        let survivors = leaves
        // Deliberately not `remove`: that one refuses to take an item off the
        // screen, and this is not taking it off the screen, it is picking it
        // up. Moving the map is allowed; closing it is not.
        detach(kind)
        // The group that was dropped onto may have been the one that just
        // vanished, in which case there is nowhere to put this back.
        guard leaves.contains(where: { $0.id == leafID }) else {
            if let first = leaves.first { insert(kind, into: first.id, edge: nil) }
            else if survivors.isEmpty { root = .leaf([kind]) }
            return
        }
        insert(kind, into: leafID, edge: edge, at: index)
    }

    /// How much of a split the first side takes. Clamped, because a divider
    /// dragged to the end would otherwise leave a pane that cannot be seen and
    /// cannot be grabbed to bring back.
    mutating func setRatio(_ splitID: UUID, _ ratio: Double) {
        root = Self.map(root) { node in
            guard case .split(let id, let axis, _, let a, let b) = node, id == splitID else {
                return node
            }
            return .split(id: id, axis: axis, ratio: min(0.85, max(0.15, ratio)),
                          first: a, second: b)
        }
    }

    // MARK: - Walking the tree

    /// Rebuilds the tree, applying `body` to every node bottom-up.
    private static func map(_ node: DockNode<Item>,
                            _ body: (DockNode<Item>) -> DockNode<Item>) -> DockNode<Item> {
        switch node {
        case .leaf:
            return body(node)
        case .split(let id, let axis, let ratio, let first, let second):
            let rebuilt = DockNode<Item>.split(id: id, axis: axis, ratio: ratio,
                                               first: map(first, body),
                                               second: map(second, body))
            return body(rebuilt)
        }
    }

    /// Drops empty groups, and collapses any split left with one child.
    private static func prune(_ node: DockNode<Item>) -> DockNode<Item>? {
        switch node {
        case .leaf(_, let panes, _):
            return panes.isEmpty ? nil : node
        case .split(let id, let axis, let ratio, let first, let second):
            switch (prune(first), prune(second)) {
            case (nil, nil): return nil
            case (let a?, nil): return a
            case (nil, let b?): return b
            case (let a?, let b?):
                return .split(id: id, axis: axis, ratio: ratio, first: a, second: b)
            }
        }
    }

    // MARK: - Surviving a restart

    /// A layout read back from disk, made safe to draw.
    ///
    /// Anything could be in that string: a layout written by an older version,
    /// a hand-edited preference, a pane that no longer exists. Rather than
    /// trusting it, every invariant the operations rely on is re-established —
    /// one place per pane, an active tab that is really in its group, a ratio
    /// that leaves both sides visible — and anything left over is dropped.
    static func sanitised(_ node: DockNode<Item>) -> DockLayout {
        var seen: Set<Item> = []
        func clean(_ node: DockNode<Item>) -> DockNode<Item>? {
            switch node {
            case .leaf(let id, let panes, let active):
                let unique = panes.filter { seen.insert($0).inserted }
                guard !unique.isEmpty else { return nil }
                return .leaf(id: id, panes: unique,
                             active: unique.contains(active) ? active : unique[0])
            case .split(let id, let axis, let ratio, let first, let second):
                switch (clean(first), clean(second)) {
                case (nil, nil): return nil
                case (let a?, nil): return a
                case (nil, let b?): return b
                case (let a?, let b?):
                    return .split(id: id, axis: axis, ratio: min(0.85, max(0.15, ratio)),
                                  first: a, second: b)
                }
            }
        }
        guard let cleaned = clean(node) else { return .standard }
        return DockLayout(root: cleaned)
    }

    static func decoded(from json: String) -> DockLayout {
        guard !json.isEmpty, let data = json.data(using: .utf8),
              let node = try? JSONDecoder().decode(DockNode<Item>.self, from: data) else {
            return .standard
        }
        return sanitised(node)
    }

    var encoded: String {
        guard let data = try? JSONEncoder().encode(root) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}

/// Where a drop lands, worked out from a rectangle and a point.
///
/// Separate from the gesture that produces the point, because "which quarter of
/// this pane is the pointer in" is arithmetic and arithmetic can be tested. The
/// gesture is not.
enum DockGeometry {
    /// How far into the pane an edge zone reaches. Under a third, so the middle
    /// — join this group as a tab — stays the easiest thing to hit, and a pane
    /// dropped near a border still means "put it beside this one".
    static let margin = 0.28

    /// The edge nearest the point, or nil for the middle.
    static func edge(in rect: CGRect, at point: CGPoint) -> DockEdge? {
        guard rect.width > 1, rect.height > 1 else { return nil }
        let x = (point.x - rect.minX) / rect.width
        let y = (point.y - rect.minY) / rect.height
        let distances: [(DockEdge, Double)] = [
            (.leading, x), (.trailing, 1 - x), (.top, y), (.bottom, 1 - y),
        ]
        guard let nearest = distances.min(by: { $0.1 < $1.1 }),
              nearest.1 < margin else { return nil }
        return nearest.0
    }

    /// Which gap of a tab strip the pointer is over: how many of the tabs
    /// already there sit to its left. A tab counts once the pointer is past
    /// its middle, which is where a reader's eye puts the boundary.
    static func tabIndex(among tabs: [CGRect], at x: CGFloat) -> Int {
        tabs.filter { $0.midX < x }.count
    }

    /// The area the pane would take, so the drop can be shown before it
    /// happens rather than explained afterwards.
    static func preview(in rect: CGRect, edge: DockEdge?) -> CGRect {
        guard let edge else { return rect }
        switch edge {
        case .leading:  return CGRect(x: rect.minX, y: rect.minY,
                                      width: rect.width / 2, height: rect.height)
        case .trailing: return CGRect(x: rect.midX, y: rect.minY,
                                      width: rect.width / 2, height: rect.height)
        case .top:      return CGRect(x: rect.minX, y: rect.minY,
                                      width: rect.width, height: rect.height / 2)
        case .bottom:   return CGRect(x: rect.minX, y: rect.midY,
                                      width: rect.width, height: rect.height / 2)
        }
    }
}

/// What a dock can hold.
///
/// The layout algebra never cared what a pane *was* — it moves opaque things
/// between rectangles — and writing it against one enum was what stopped the
/// window from using it. Two docks now share it: the panes inside the map, and
/// the tools inside the window.
protocol DockItem: Hashable, Codable, Identifiable, CaseIterable {
    /// What the tab says.
    var key: L10n.K { get }
    var icon: String { get }
    /// The colour the icon is drawn in wherever the item is named, or nil for
    /// the text colour. One colour per tool is what lets a tab, a card and a
    /// menu entry be recognised as the same thing without reading any of them.
    var tint: Color? { get }
    /// Which items belong beside each other when one is added from a menu
    /// rather than dropped somewhere. A table joins the tables.
    var affinity: Int { get }
    /// Whether it can be taken off the screen at all. It can always be moved.
    var isClosable: Bool { get }
    /// The arrangement before the user has moved anything.
    static var standardLayout: DockNode<Self> { get }
}

extension PaneKind: DockItem {
    /// The panes are seven views of one tool, so they share its neutral ink
    /// rather than competing with the tools' colours one level up.
    var tint: Color? { nil }
    var affinity: Int { isPicture ? 0 : 1 }
    /// Every pane is a view of the map and none of them is the map, so any of
    /// them can be closed and added back from the `+`.
    var isClosable: Bool { true }

    /// The screen the map had before there was a dock: pictures on the left,
    /// tables on the right, each group's members as tabs. Nothing is lost by
    /// not touching it.
    static var standardLayout: DockNode<PaneKind> {
        .split(id: UUID(), axis: .horizontal, ratio: 0.58,
               first: .leaf([.treemap, .sunburst, .icicle]),
               second: .leaf([.contents, .largest, .types, .copies]))
    }
}

extension ModuleTab: DockItem {
    /// The map produces the scan the rest read, so it keeps its own company.
    var affinity: Int { self == .map || self == .home ? 0 : 1 }

    /// Home alone. The map used to open beside it, from when it was the app
    /// and the rest were extras; every tool is one card away now, and none of
    /// them is opened on the user's behalf.
    static var standardLayout: DockNode<ModuleTab> {
        .leaf(id: UUID(), panes: [.home], active: .home)
    }
}

/// The two docks, named so the rest of the app does not spell out a generic
/// parameter to say something as ordinary as "the layout".
typealias PaneDock = DockLayout<PaneKind>
typealias ToolDock = DockLayout<ModuleTab>
