import CoreGraphics
import Foundation
import TrikeProtocol

/// One node of a window's tiled layout (`session.view` → `windows[].layers[].layout`).
public indirect enum LayoutNode: Sendable, Hashable {
    case pane(blockID: String)
    /// `ratio` is the share `before` takes: the left side of a horizontal split, the top of a
    /// vertical one.
    case split(id: String, direction: SplitDirection, ratio: Double, before: LayoutNode, after: LayoutNode)

    /// The pane block IDs in reading order (depth-first, `before` first).
    var blockIDs: [String] {
        switch self {
        case .pane(let blockID): [blockID]
        case .split(_, _, _, let before, let after): before.blockIDs + after.blockIDs
        }
    }

    /// The tree with only the panes in `kept`; a split losing a side collapses to the other side.
    func restricted(to kept: Set<String>) -> LayoutNode? {
        switch self {
        case .pane(let blockID):
            return kept.contains(blockID) ? self : nil
        case .split(let id, let direction, let ratio, let before, let after):
            let before = before.restricted(to: kept)
            let after = after.restricted(to: kept)
            guard let before else { return after }
            guard let after else { return before }
            return .split(id: id, direction: direction, ratio: ratio, before: before, after: after)
        }
    }
}

/// `horizontal` puts `before` on the left, `vertical` puts it on top.
public enum SplitDirection: String, Sendable, Hashable { case horizontal, vertical }

/// A window's panes as Rex lays them out: the tree of its (first, not minimized) tiled layer, plus
/// the blocks of its other layers. Pure: frames and the whole-window check are computed for any
/// size and cell size.
public struct WindowLayout: Sendable, Hashable {
    /// A pane smaller than this (in cells) is too small to use: the window shows one pane at a time.
    public static let minColumns = 60
    public static let minRows = 12
    /// Points between two panes.
    public static let divider: CGFloat = 1

    public let root: LayoutNode?  // nil: no tiled layer
    public let floatingBlockIDs: [String]  // blocks of floating layers, back to front

    public init(root: LayoutNode?, floatingBlockIDs: [String] = []) {
        self.root = root
        self.floatingBlockIDs = floatingBlockIDs
    }

    /// The tiled panes in reading order (depth-first, `before` first).
    public var tiledBlockIDs: [String] { root?.blockIDs ?? [] }

    /// The layout with only the blocks in `kept` (a window's terminal panes): pruned from the tree
    /// (a split losing a side collapses to the other side) and from `floatingBlockIDs`.
    public func restricted(to kept: Set<String>) -> WindowLayout {
        WindowLayout(root: root?.restricted(to: kept), floatingBlockIDs: floatingBlockIDs.filter(kept.contains))
    }

    /// Reads one window of a `session.view` result. The first layer with `kind == "tiled"` and no
    /// `state: "minimized"` gives the tree; the blocks of every other layer, and those of the tiled
    /// layer missing from its tree (a malformed or unparsable layout), are `floatingBlockIDs`, in
    /// the view's order (back to front), so every block stays reachable. A malformed node is
    /// skipped (a split missing a side collapses to the other side).
    public static func parse(window: JSONValue) -> WindowLayout {
        let layers = window["layers"]?.arrayValue ?? []
        let tiledIndex = layers.firstIndex {
            $0["kind"]?.stringValue == "tiled" && $0["state"]?.stringValue != "minimized"
        }
        let root = tiledIndex.flatMap { node(layers[$0]["layout"]) }
        var seen = Set(root?.blockIDs ?? [])
        var floating: [String] = []
        for layer in layers {
            for block in layer["blocks"]?.arrayValue ?? [] {
                guard let id = block["block_id"]?.stringValue, seen.insert(id).inserted else { continue }
                floating.append(id)
            }
        }
        return WindowLayout(root: root, floatingBlockIDs: floating)
    }

    private static func node(_ value: JSONValue?) -> LayoutNode? {
        guard let value else { return nil }
        if let split = value["split"] {
            let before = node(split["before"])
            let after = node(split["after"])
            guard let before else { return after }
            guard let after else { return before }
            let direction = split["direction"]?.stringValue.flatMap(SplitDirection.init(rawValue:)) ?? .horizontal
            var ratio = 0.5
            if case .number(let number)? = split["ratio"], number.isFinite { ratio = min(max(number, 0), 1) }
            return .split(
                id: split["split_id"]?.stringValue ?? "", direction: direction, ratio: ratio, before: before,
                after: after)
        }
        if let id = value["block_id"]?.stringValue, !id.isEmpty { return .pane(blockID: id) }
        return nil
    }

    /// Every pane in the order the eye finds it: the tiled ones by their frames, top to bottom and
    /// then left to right (a pane starting higher comes first), then the floating ones.
    public var visualOrder: [String] {
        let frames = frames(in: CGSize(width: 10_000, height: 10_000), divider: 0)
        let tiled = tiledBlockIDs.sorted { a, b in
            guard let first = frames[a], let second = frames[b] else { return false }
            if abs(first.minY - second.minY) > 0.5 { return first.minY < second.minY }
            return first.minX < second.minX
        }
        return tiled + floatingBlockIDs
    }

    /// Each tiled pane's frame in a window of `size`, with `divider` points between panes. A split
    /// gives `before` `(length − divider) × ratio`, rounded to whole points; `after` gets the rest
    /// past the divider.
    public func frames(in size: CGSize, divider: CGFloat) -> [String: CGRect] {
        var out: [String: CGRect] = [:]
        if let root { Self.layout(root, in: CGRect(origin: .zero, size: size), divider: divider, into: &out) }
        return out
    }

    private static func layout(_ node: LayoutNode, in rect: CGRect, divider: CGFloat, into out: inout [String: CGRect]) {
        switch node {
        case .pane(let blockID):
            out[blockID] = rect
        case .split(_, let direction, let ratio, let before, let after):
            switch direction {
            case .horizontal:
                let first = max(((rect.width - divider) * ratio).rounded(), 0)
                let rest = max(rect.width - first - divider, 0)
                layout(before, in: CGRect(x: rect.minX, y: rect.minY, width: first, height: rect.height), divider: divider, into: &out)
                layout(
                    after, in: CGRect(x: rect.minX + first + divider, y: rect.minY, width: rest, height: rect.height),
                    divider: divider, into: &out)
            case .vertical:
                let first = max(((rect.height - divider) * ratio).rounded(), 0)
                let rest = max(rect.height - first - divider, 0)
                layout(before, in: CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: first), divider: divider, into: &out)
                layout(
                    after, in: CGRect(x: rect.minX, y: rect.minY + first + divider, width: rect.width, height: rest),
                    divider: divider, into: &out)
            }
        }
    }

    /// Every tiled pane holds at least `minColumns × minRows` cells of `cell` points (inner padding
    /// is the caller's: pass the renderer's cell size). False without a tiled layer.
    public func fits(in size: CGSize, cell: CGSize, minColumns: Int, minRows: Int, divider: CGFloat) -> Bool {
        let frames = frames(in: size, divider: divider)
        guard !frames.isEmpty else { return false }
        let width = CGFloat(minColumns) * cell.width
        let height = CGFloat(minRows) * cell.height
        return frames.values.allSatisfy { $0.width >= width && $0.height >= height }
    }

    /// How to show `layout` in `size`: the whole window when it has one tiled pane or every pane
    /// fits, else one pane (`preferred` if it is still in the window, else the first); `.none`
    /// when the window has no pane.
    public static func mode(for layout: WindowLayout, in size: CGSize, cell: CGSize, preferred: String?) -> PaneMode {
        guard let first = layout.tiledBlockIDs.first ?? layout.floatingBlockIDs.first else { return .none }
        if layout.tiledBlockIDs.count > 1,
            layout.fits(in: size, cell: cell, minColumns: minColumns, minRows: minRows, divider: divider)
        {
            return .whole
        }
        if layout.tiledBlockIDs.count == 1 { return .whole }
        let shown =
            preferred.flatMap { id in (layout.tiledBlockIDs + layout.floatingBlockIDs).contains(id) ? id : nil } ?? first
        return .single(blockID: shown)
    }
}

/// How a window's panes are shown on the phone: all of them laid out as on the desktop, or one;
/// `none` for a window without panes.
public enum PaneMode: Sendable, Hashable { case whole, single(blockID: String), none }
