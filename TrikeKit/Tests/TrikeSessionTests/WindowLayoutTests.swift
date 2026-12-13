import CoreGraphics
import Testing
import TrikeProtocol

@testable import TrikeSession

private func pane(_ id: String, _ rect: [Double] = [0, 0, 1, 1]) -> JSONValue {
    ["rect": .array(rect.map { .number($0) }), "block_id": .string(id)]
}

private func split(_ direction: String, _ ratio: Double, _ before: JSONValue?, _ after: JSONValue?) -> JSONValue {
    var body: [String: JSONValue] = ["split_id": "split:1", "direction": .string(direction), "ratio": .number(ratio)]
    if let before { body["before"] = before }
    if let after { body["after"] = after }
    return ["rect": [0, 0, 1, 1], "split": .object(body)]
}

private func layer(_ kind: String, _ layout: JSONValue?, blocks: [String], state: String? = nil) -> JSONValue {
    var object: [String: JSONValue] = [
        "layer_id": .string("layer:\(kind)"), "kind": .string(kind), "bounds": [0, 0, 1, 1],
        "blocks": .array(blocks.map { ["block_id": .string($0)] }),
    ]
    if let layout { object["layout"] = layout }
    if let state { object["state"] = .string(state) }
    return .object(object)
}

private func window(_ layers: [JSONValue]) -> JSONValue {
    ["window_id": "w", "label": "W", "focused_block_id": "B1", "layers": .array(layers)]
}

/// The research example: B1 on the left (0.6) | B2 over B3 (0.7) on the right.
private let research = window([
    layer(
        "tiled",
        split("horizontal", 0.6, pane("B1"), split("vertical", 0.7, pane("B2"), pane("B3"))),
        blocks: ["B1", "B2", "B3"])
])

private let cell = CGSize(width: 8, height: 16)

@Test func parsesTheResearchExample() {
    let layout = WindowLayout.parse(window: research)
    #expect(layout.tiledBlockIDs == ["B1", "B2", "B3"])
    #expect(layout.floatingBlockIDs.isEmpty)
    #expect(
        layout.root
            == .split(
                id: "split:1", direction: .horizontal, ratio: 0.6, before: .pane(blockID: "B1"),
                after: .split(
                    id: "split:1", direction: .vertical, ratio: 0.7, before: .pane(blockID: "B2"),
                    after: .pane(blockID: "B3"))))
}

@Test func framesOfTheResearchExample() {
    let frames = WindowLayout.parse(window: research).frames(in: CGSize(width: 1000, height: 600), divider: 1)
    #expect(frames["B1"] == CGRect(x: 0, y: 0, width: 599, height: 600))
    #expect(frames["B2"] == CGRect(x: 600, y: 0, width: 400, height: 419))
    #expect(frames["B3"] == CGRect(x: 600, y: 420, width: 400, height: 180))
}

@Test func fitsAroundTheMinimumBoundary() {
    // Two panes side by side, 0.5 each: each gets (w − 1) / 2 points.
    let layout = WindowLayout(
        root: .split(id: "s", direction: .horizontal, ratio: 0.5, before: .pane(blockID: "a"), after: .pane(blockID: "b")))
    let minWidth = CGFloat(WindowLayout.minColumns) * cell.width  // 480
    let minHeight = CGFloat(WindowLayout.minRows) * cell.height  // 192
    let exact = CGSize(width: minWidth * 2 + 1, height: minHeight)
    #expect(layout.fits(in: exact, cell: cell, minColumns: 60, minRows: 12, divider: 1))
    #expect(!layout.fits(in: CGSize(width: exact.width - 2, height: minHeight), cell: cell, minColumns: 60, minRows: 12, divider: 1))
    #expect(!layout.fits(in: CGSize(width: exact.width, height: minHeight - 1), cell: cell, minColumns: 60, minRows: 12, divider: 1))
    #expect(!WindowLayout(root: nil).fits(in: exact, cell: cell, minColumns: 60, minRows: 12, divider: 1))
}

@Test func modeShowsOnePaneWholeEvenWhenSmall() {
    let layout = WindowLayout(root: .pane(blockID: "only"))
    #expect(WindowLayout.mode(for: layout, in: CGSize(width: 100, height: 100), cell: cell, preferred: nil) == .whole)
}

@Test func modeIsWholeWhenEveryPaneFits() {
    let layout = WindowLayout.parse(window: research)
    #expect(WindowLayout.mode(for: layout, in: CGSize(width: 2000, height: 1200), cell: cell, preferred: "B2") == .whole)
}

@Test func modeFallsBackToOnePaneWhenTooSmall() {
    let layout = WindowLayout.parse(window: research)
    let phone = CGSize(width: 390, height: 700)
    #expect(WindowLayout.mode(for: layout, in: phone, cell: cell, preferred: "B2") == .single(blockID: "B2"))
    // The preferred pane is gone: the first one.
    #expect(WindowLayout.mode(for: layout, in: phone, cell: cell, preferred: "gone") == .single(blockID: "B1"))
    #expect(WindowLayout.mode(for: layout, in: phone, cell: cell, preferred: nil) == .single(blockID: "B1"))
}

@Test func floatingLayerBlocksAreFloating() {
    let layout = WindowLayout.parse(
        window: window([
            layer("tiled", split("horizontal", 0.5, pane("a"), pane("b")), blocks: ["a", "b"]),
            layer("floating", pane("f1"), blocks: ["f1"]),
            layer("floating", pane("f2"), blocks: ["f2"]),
        ]))
    #expect(layout.tiledBlockIDs == ["a", "b"])
    #expect(layout.floatingBlockIDs == ["f1", "f2"])
    // A floating pane is preferred over the first tiled one when it is the user's pick.
    #expect(
        WindowLayout.mode(for: layout, in: CGSize(width: 300, height: 300), cell: cell, preferred: "f2")
            == .single(blockID: "f2"))
}

@Test func minimizedTiledLayerIsIgnored() {
    let layout = WindowLayout.parse(
        window: window([
            layer("tiled", pane("hidden"), blocks: ["hidden"], state: "minimized"),
            layer("tiled", pane("shown"), blocks: ["shown"]),
        ]))
    #expect(layout.root == .pane(blockID: "shown"))
    #expect(layout.tiledBlockIDs == ["shown"])
}

@Test func splitMissingASideCollapses() {
    let layout = WindowLayout.parse(
        window: window([layer("tiled", split("vertical", 0.5, nil, pane("b")), blocks: ["b"])]))
    #expect(layout.root == .pane(blockID: "b"))
    let empty = WindowLayout.parse(window: window([layer("tiled", ["rect": [0, 0, 1, 1]], blocks: [])]))
    #expect(empty.root == nil)
    #expect(WindowLayout.mode(for: empty, in: CGSize(width: 100, height: 100), cell: cell, preferred: nil) == .none)
}

@Test func tiledBlocksMissingFromTheTreeStayReachable() {
    // An unparsable tiled layout: its blocks become floating, before the later layers'.
    let broken = WindowLayout.parse(
        window: window([
            layer("tiled", ["rect": [0, 0, 1, 1], "split": ["direction": "horizontal"]], blocks: ["a", "b"]),
            layer("floating", pane("f"), blocks: ["f"]),
        ]))
    #expect(broken.root == nil)
    #expect(broken.floatingBlockIDs == ["a", "b", "f"])
    // A tree missing one of the layer's blocks.
    let partial = WindowLayout.parse(window: window([layer("tiled", pane("a"), blocks: ["a", "b"])]))
    #expect(partial.tiledBlockIDs == ["a"])
    #expect(partial.floatingBlockIDs == ["b"])
}

@Test func restrictedPrunesAndCollapses() {
    let layout = WindowLayout(
        root: .split(
            id: "s1", direction: .horizontal, ratio: 0.6, before: .pane(blockID: "web"),
            after: .split(id: "s2", direction: .vertical, ratio: 0.7, before: .pane(blockID: "B2"), after: .pane(blockID: "B3"))),
        floatingBlockIDs: ["f", "tool"])
    let kept = layout.restricted(to: ["B2", "B3", "f"])
    #expect(
        kept.root
            == .split(id: "s2", direction: .vertical, ratio: 0.7, before: .pane(blockID: "B2"), after: .pane(blockID: "B3")))
    #expect(kept.floatingBlockIDs == ["f"])
    let single = layout.restricted(to: ["B3"])
    #expect(single.root == .pane(blockID: "B3"))
    #expect(WindowLayout.mode(for: single, in: CGSize(width: 10, height: 10), cell: cell, preferred: nil) == .whole)
    #expect(layout.restricted(to: []) == WindowLayout(root: nil))
}

@Test func visualOrderReadsTopToBottomThenLeftToRight() {
    // A over B on the left, C full height on the right: depth-first is A B C, the eye reads A C B.
    let layout = WindowLayout(
        root: .split(
            id: "s1", direction: .horizontal, ratio: 0.5,
            before: .split(
                id: "s2", direction: .vertical, ratio: 0.5, before: .pane(blockID: "A"), after: .pane(blockID: "B")),
            after: .pane(blockID: "C")),
        floatingBlockIDs: ["F"])
    #expect(layout.tiledBlockIDs == ["A", "B", "C"])
    #expect(layout.visualOrder == ["A", "C", "B", "F"])
}
