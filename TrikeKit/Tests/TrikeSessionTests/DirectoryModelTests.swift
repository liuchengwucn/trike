import Testing
import TrikeProtocol

@testable import TrikeSession

private let terminal = "com.superlogical.terminal"

private func block(_ id: String, owner: String? = nil, creator: String = terminal) -> JSONValue {
    var object: [String: JSONValue] = ["block_id": .string(id), "label": "shell", "creator_name": .string(creator)]
    if let owner { object["owner"] = .string(owner) }
    return .object(object)
}

private func window(_ id: String, _ label: String, _ blocks: [String]) -> JSONValue {
    [
        "window_id": .string(id), "label": .string(label),
        "layers": [["blocks": .array(blocks.map { ["block_id": .string($0)] })]],
    ]
}

private func view(_ windows: [JSONValue], revision: Int = 1) -> JSONValue {
    ["revision": .int(revision), "windows": .array(windows)]
}

private func event(_ seq: Int, _ type: String, _ payload: JSONValue) -> JSONValue {
    ["type": "event", "seq": .int(seq), "payload": ["type": .string(type), "payload": payload]]
}

private func sessionEvent(_ seq: Int, _ session: String, _ type: String, _ payload: JSONValue) -> JSONValue {
    event(seq, "session_event", ["session_id": .string(session), "event": ["type": .string(type), "payload": payload]])
}

private func blockEvent(_ seq: Int, _ block: String, _ name: String, _ payload: JSONValue, session: String = "s")
    -> JSONValue
{
    sessionEvent(seq, session, "block_event", ["block_id": .string(block), "name": .string(name), "payload": payload])
}

private func statusChanged(_ seq: Int, _ block: String, id: String = "", state: String) -> JSONValue {
    blockEvent(seq, block, "program_status_changed", ["id": .string(id), "record": ["state": .string(state)]])
}

private func sessionList(_ ids: [String]) -> JSONValue {
    ["sessions": .array(ids.map { ["session_id": .string($0), "label": .string("L-\($0)")] })]
}

/// A model with session `s` holding blocks b1, b2 (window w1).
private func loaded() -> DirectoryModel {
    var model = DirectoryModel()
    _ = model.finishSessions(sessionList(["s"]), seq: 0)
    _ = model.finishLayout(
        sessionID: "s", view: view([window("w1", "Main", ["b1", "b2"])]),
        blocks: ["blocks": [block("b1"), block("b2")]], seq: 0)
    return model
}

@Test func layoutFollowsWindowOrderAndPutsDetachedLast() {
    var model = DirectoryModel()
    _ = model.finishSessions(sessionList(["s"]), seq: 0)
    let effects = model.finishLayout(
        sessionID: "s",
        view: view([window("w1", "One", ["b3", "b1"]), window("w2", "Two", ["b2"])]),
        blocks: ["blocks": [block("b0"), block("b1"), block("b2"), block("b3"), block("web", creator: "x.web")]],
        seq: 0)
    let blocks = model.blocks(sessionID: "s", me: nil)
    #expect(blocks.map(\.id) == ["b3", "b1", "b2", "b0"])
    #expect(blocks.map(\.windowLabel) == ["One", "One", "Two", nil])
    #expect(blocks.map(\.windowID) == ["w1", "w1", "w2", nil])
    #expect(effects == [.fetchDetails(sessionID: "s", blockIDs: ["b3", "b1", "b2", "b0"])])
    #expect(model.sessions().first?.terminalCount == 4)
}

@Test func ownerMapping() {
    var model = DirectoryModel()
    _ = model.finishSessions(sessionList(["s"]), seq: 0)
    _ = model.finishLayout(
        sessionID: "s", view: view([window("w", "W", ["a", "b", "c"])]),
        blocks: ["blocks": [block("a", owner: "me"), block("b"), block("c", owner: "mac")]], seq: 0)
    #expect(model.blocks(sessionID: "s", me: "me").map(\.owner) == [.thisDevice, .none, .other])
}

@Test func secondLayoutFetchesNoDetailsAndOldRevisionIgnored() {
    var model = loaded()
    let blocks: JSONValue = ["blocks": [block("b1"), block("b2")]]
    let again = model.finishLayout(
        sessionID: "s", view: view([window("w1", "Main", ["b1", "b2"])]), blocks: blocks, seq: 0)
    #expect(again.isEmpty)
    // Revision 0 < applied 1: ignored.
    _ = model.finishLayout(sessionID: "s", view: view([window("w1", "Old", ["b2"])], revision: 0), blocks: blocks, seq: 0)
    #expect(model.blocks(sessionID: "s", me: nil).map(\.id) == ["b1", "b2"])
    #expect(model.blocks(sessionID: "s", me: nil).first?.windowLabel == "Main")
}

@Test func statusEventsUpdateBlocksAndCounts() {
    var model = loaded()
    _ = model.apply(event: statusChanged(1, "b1", state: "working"))
    #expect(model.blocks(sessionID: "s", me: nil).first?.status?.state == .working)
    #expect(model.sessions().first?.counts == StatusCounts(working: 1))

    _ = model.apply(event: statusChanged(2, "b1", id: "child", state: "blocked"))
    #expect(model.blocks(sessionID: "s", me: nil).first?.status?.state == .blocked)
    #expect(model.sessions().first?.counts == StatusCounts(blocked: 1))
    #expect(model.blockedBlockIDs == ["b1"])

    _ = model.apply(event: blockEvent(3, "b1", "program_status_removed", ["ids": [""], "reason": "gone"]))
    #expect(model.blocks(sessionID: "s", me: nil).first?.status?.state == .blocked)
    _ = model.apply(event: blockEvent(4, "b1", "program_status_removed", ["ids": ["child"], "reason": "gone"]))
    #expect(model.blocks(sessionID: "s", me: nil).first?.status == nil)
    #expect(model.sessions().first?.counts.isEmpty == true)
}

@Test func titleEventUpdatesTitle() {
    var model = loaded()
    _ = model.apply(event: blockEvent(1, "b2", "title_changed", ["title": "vim"]))
    #expect(model.block(id: "b2", me: nil)?.title == "vim")
}

@Test func seqRuleSkipsEventsAlreadyInResult() {
    var model = loaded()
    model.beginFetch(.status("b1"))
    _ = model.apply(event: statusChanged(1, "b1", state: "working"))
    _ = model.apply(event: statusChanged(2, "b1", state: "blocked"))
    // Held, not applied yet.
    #expect(model.block(id: "b1", me: nil)?.status == nil)
    _ = model.finishStatus(blockID: "b1", records: ["records": [["state": "done"]]], seq: 1)
    #expect(model.block(id: "b1", me: nil)?.status?.state == .blocked)
}

@Test func seqRuleDropsOlderHeldEventsOverResult() {
    var model = loaded()
    model.beginFetch(.status("b1"))
    _ = model.apply(event: statusChanged(1, "b1", state: "blocked"))
    _ = model.finishStatus(blockID: "b1", records: ["records": [["state": "done"]]], seq: 1)
    #expect(model.block(id: "b1", me: nil)?.status?.state == .done)
}

@Test func abandonedFetchAppliesHeldEvents() {
    var model = loaded()
    model.beginFetch(.status("b1"))
    _ = model.apply(event: statusChanged(1, "b1", state: "error"))
    _ = model.abandonFetch(.status("b1"))
    #expect(model.block(id: "b1", me: nil)?.status?.state == .error)
}

@Test func seqGapResyncsAndResetAcceptsSeqOne() {
    var model = loaded()
    #expect(model.apply(event: statusChanged(1, "b1", state: "working")).isEmpty)
    #expect(model.apply(event: statusChanged(3, "b1", state: "done")).contains(.resync))
    model.resetConnection()
    #expect(model.apply(event: statusChanged(1, "b1", state: "working")).isEmpty)
}

@Test func structuralEventsRefetchLayout() {
    var model = loaded()
    #expect(model.apply(event: sessionEvent(1, "s", "window_created", [:])) == [.refetchLayout("s")])
    // Applied revision is 1.
    #expect(model.apply(event: sessionEvent(2, "s", "session_view_changed", ["revision": 1])).isEmpty)
    #expect(model.apply(event: sessionEvent(3, "s", "session_view_changed", ["revision": 2])) == [.refetchLayout("s")])
    #expect(model.apply(event: sessionEvent(4, "s", "block_closed", ["block_id": "b1"])) == [.refetchLayout("s")])
    #expect(model.blocks(sessionID: "s", me: nil).map(\.id) == ["b2"])
    #expect(model.block(id: "b1", me: nil) == nil)
}

@Test func sessionLevelEvents() {
    var model = DirectoryModel()
    _ = model.finishSessions(sessionList(["a", "b", "c"]), seq: 0)
    _ = model.apply(event: event(1, "session_moved", ["session_id": "c", "before_session_id": "a"]))
    #expect(model.sessionOrder == ["c", "a", "b"])
    _ = model.apply(event: event(2, "session_moved", ["session_id": "c"]))
    #expect(model.sessionOrder == ["a", "b", "c"])
    _ = model.apply(event: event(3, "session_destroyed", ["session_id": "b"]))
    #expect(model.sessionOrder == ["a", "c"])
    let effects = model.apply(event: event(4, "session_created", ["session": ["session_id": "d", "label": "new"]]))
    #expect(effects == [.refetchLayout("d")])
    #expect(model.sessions().map(\.id) == ["a", "c", "d"])
    #expect(model.apply(event: event(5, "event_dropped", [:])) == [.resync])
}

@Test func unknownSessionOrBlockEventsChangeNothing() {
    var model = loaded()
    #expect(model.apply(event: statusChanged(1, "nope", state: "blocked")).isEmpty)
    #expect(model.apply(event: blockEvent(2, "b1", "title_changed", ["title": "x"], session: "ghost")).isEmpty)
    #expect(model.blockedBlockIDs.isEmpty)
    #expect(model.block(id: "b1", me: nil)?.title == nil)
    #expect(model.sessions().count == 1)
}

@Test func fullSyncRefetchesDetailsOfKnownBlocks() {
    var model = loaded()
    let blocks: JSONValue = ["blocks": [block("b1"), block("b2"), block("b3")]]
    let plain = model.finishLayout(
        sessionID: "s", view: view([window("w1", "Main", ["b1", "b2", "b3"])]), blocks: blocks, seq: 0)
    #expect(plain == [.fetchDetails(sessionID: "s", blockIDs: ["b3"])])
    model.beginFullSync()
    let effects = model.finishLayout(
        sessionID: "s", view: view([window("w1", "Main", ["b1", "b3"])]), blocks: ["blocks": [block("b1"), block("b3")]],
        seq: 0)
    #expect(effects == [.fetchDetails(sessionID: "s", blockIDs: ["b1", "b3"])])
    let again = model.finishLayout(
        sessionID: "s", view: view([window("w1", "Main", ["b1", "b3"])]), blocks: ["blocks": [block("b1"), block("b3")]],
        seq: 0)
    #expect(again.isEmpty)
}

@Test func olderOverlappingLayoutResultIsIgnored() {
    var model = loaded()
    model.beginFetch(.layout("s"))
    model.beginFetch(.layout("s"))
    // An owner change between the two fetches' snapshots.
    _ = model.apply(event: sessionEvent(5, "s", "block_owner_changed", ["block_id": "b1", "owner": "mac"]))
    let newer: JSONValue = ["blocks": [block("b1", owner: "mac"), block("b2")]]
    _ = model.finishLayout(sessionID: "s", view: view([window("w1", "Main", ["b1", "b2"])]), blocks: newer, seq: 6)
    let older: JSONValue = ["blocks": [block("b1"), block("b2")]]
    _ = model.finishLayout(sessionID: "s", view: view([window("w1", "Main", ["b1", "b2"])]), blocks: older, seq: 3)
    #expect(model.block(id: "b1", me: nil)?.owner == .other)
    // Holds are released: later events apply directly.
    _ = model.apply(event: sessionEvent(6, "s", "block_owner_changed", ["block_id": "b1", "owner": "me"]))
    #expect(model.block(id: "b1", me: "me")?.owner == .thisDevice)
}

@Test func ownerChangeHeldDuringLayoutFetchSurvives() {
    var model = loaded()
    model.beginFetch(.layout("s"))
    _ = model.apply(event: sessionEvent(5, "s", "block_owner_changed", ["block_id": "b1", "owner": "mac"]))
    _ = model.finishLayout(
        sessionID: "s", view: view([window("w1", "Main", ["b1", "b2"])]), blocks: ["blocks": [block("b1"), block("b2")]],
        seq: 4)
    #expect(model.block(id: "b1", me: nil)?.owner == .other)
}

@Test func blockClosedDuringLayoutFetchStaysClosed() {
    var model = loaded()
    model.beginFetch(.layout("s"))
    _ = model.apply(event: sessionEvent(1, "s", "block_closed", ["block_id": "b1"]))
    #expect(model.block(id: "b1", me: nil) != nil)  // held
    let effects = model.finishLayout(
        sessionID: "s", view: view([window("w1", "Main", ["b1", "b2"])], revision: 1),
        blocks: ["blocks": [block("b1"), block("b2")]], seq: 0)
    #expect(effects.contains(.refetchLayout("s")))
    #expect(model.blocks(sessionID: "s", me: nil).map(\.id) == ["b2"])
}

@Test func sessionCreatedHeldDuringSessionsFetch() {
    var model = DirectoryModel()
    model.beginFetch(.sessions)
    _ = model.apply(event: event(1, "session_created", ["session": ["session_id": "n", "label": "new"]]))
    #expect(model.sessionOrder.isEmpty)
    let effects = model.finishSessions(sessionList(["a"]), seq: 0)
    #expect(model.sessionOrder == ["a", "n"])
    #expect(effects.contains(.refetchLayout("n")))
}

@Test func firstEventAfterResetMustBeSeqOne() {
    var model = loaded()
    #expect(model.apply(event: statusChanged(3, "b1", state: "working")).contains(.resync))
    model.resetConnection()
    #expect(model.apply(event: statusChanged(3, "b1", state: "working")).contains(.resync))
}

@Test func resetConnectionResetsRevisions() {
    var model = loaded()
    model.resetConnection()
    let effects = model.finishLayout(
        sessionID: "s", view: view([window("w1", "Main", ["b1"])], revision: 0), blocks: ["blocks": [block("b1")]],
        seq: 0)
    #expect(effects.isEmpty)
    #expect(model.blocks(sessionID: "s", me: nil).map(\.id) == ["b1"])
}

@Test func subtitlePrefersStatusText() {
    let status = BlockStatus(state: .working, text: "Thinking")
    let withStatus = BlockSummary(
        id: "b", sessionID: "s", label: "shell", owner: .none, title: "vim", status: status)
    #expect(withStatus.subtitle == "Thinking")
    let without = BlockSummary(id: "b", sessionID: "s", label: "shell", owner: .none, windowLabel: "Window 1a2b3c4d", title: "vim")
    #expect(without.subtitle == nil)
    let titled = BlockSummary(id: "b", sessionID: "s", label: "shell", owner: .none, windowLabel: "Work", title: "vim")
    #expect(titled.subtitle == "vim")
}

@Test func staleResultStillReplaysHeldEvents() {
    var model = loaded()
    model.beginFetch(.layout("s"))
    model.beginFetch(.layout("s"))
    let blocks: JSONValue = ["blocks": [block("b1"), block("b2")]]
    _ = model.apply(event: sessionEvent(1, "s", "window_label_changed", [:]))
    _ = model.finishLayout(sessionID: "s", view: view([window("w1", "Main", ["b1", "b2"])]), blocks: blocks, seq: 1)
    // Held because the older fetch is still in flight.
    #expect(model.apply(event: sessionEvent(2, "s", "block_closed", ["block_id": "b1"])).isEmpty)
    let effects = model.finishLayout(
        sessionID: "s", view: view([window("w1", "Main", ["b1", "b2"])]), blocks: blocks, seq: 0)
    #expect(effects == [.refetchLayout("s")])
    #expect(model.blocks(sessionID: "s", me: nil).map(\.id) == ["b2"])
}

// MARK: windows, process, pwd

private func paneNode(_ id: String) -> JSONValue { ["rect": [0, 0, 1, 1], "block_id": .string(id)] }

/// A window as `session.view` has it: a tiled layer (`tiled` side by side, horizontal 0.5 splits)
/// and one floating layer per `floating` block.
private func tiledWindow(
    _ id: String, _ label: String, tiled: [String], floating: [String] = [], focused: String? = nil
) -> JSONValue {
    func tree(_ ids: ArraySlice<String>) -> JSONValue {
        guard ids.count > 1 else { return paneNode(ids.first!) }
        return [
            "rect": [0, 0, 1, 1],
            "split": [
                "split_id": .string("split:\(ids.first!)"), "direction": "horizontal", "ratio": 0.5,
                "before": paneNode(ids.first!), "after": tree(ids.dropFirst()),
            ],
        ]
    }
    var layers: [JSONValue] = [
        ["kind": "tiled", "layout": tree(tiled[...]), "blocks": .array(tiled.map { ["block_id": .string($0)] })]
    ]
    for block in floating {
        layers.append(["kind": "floating", "layout": paneNode(block), "blocks": [["block_id": .string(block)]]])
    }
    var window: [String: JSONValue] = ["window_id": .string(id), "label": .string(label), "layers": .array(layers)]
    if let focused { window["focused_block_id"] = .string(focused) }
    return .object(window)
}

/// Session `s`: w1 "Work" (a | b, floating f, focus b), w2 with Rex's default label (c), w3 with
/// only a web block.
private func windowed() -> DirectoryModel {
    var model = DirectoryModel()
    _ = model.finishSessions(sessionList(["s"]), seq: 0)
    _ = model.finishLayout(
        sessionID: "s",
        view: view([
            tiledWindow("w1", "Work", tiled: ["a", "b"], floating: ["f"], focused: "b"),
            tiledWindow("w2", "Window 0a1b2c3d", tiled: ["c"], focused: "c"),
            tiledWindow("w3", "Web", tiled: ["web"]),
        ]),
        blocks: ["blocks": [block("a"), block("b"), block("c"), block("f"), block("web", creator: "x.web")]], seq: 0)
    return model
}

@Test func windowsFollowRexOrderWithTiledThenFloatingPanes() throws {
    let model = windowed()
    let windows = model.windows(sessionID: "s", me: nil)
    #expect(windows.map(\.id) == ["w1", "w2"])  // w3 has no terminal
    #expect(windows[0].panes.map(\.id) == ["a", "b", "f"])
    #expect(windows[0].layout.tiledBlockIDs == ["a", "b"])
    #expect(windows[0].layout.floatingBlockIDs == ["f"])
    #expect(windows[0].focusedBlockID == "b")
    #expect(windows[0].label == "Work")
    #expect(windows[1].label == nil)  // Rex's default
    #expect(windows[1].panes.map(\.id) == ["c"])
    let w2 = try #require(model.window(sessionID: "s", id: "w2", me: nil))
    #expect(w2 == windows[1])
    #expect(model.window(sessionID: "s", id: "w3", me: nil) == nil)
    #expect(model.window(sessionID: "nope", id: "w1", me: nil) == nil)
}

@Test func windowsFollowANewView() {
    var model = windowed()
    _ = model.finishLayout(
        sessionID: "s",
        view: view([tiledWindow("w2", "Window 0a1b2c3d", tiled: ["c", "a"]), tiledWindow("w1", "Work", tiled: ["b"])], revision: 2),
        blocks: ["blocks": [block("a"), block("b"), block("c")]], seq: 1)
    let windows = model.windows(sessionID: "s", me: nil)
    #expect(windows.map(\.id) == ["w2", "w1"])
    #expect(windows.map { $0.panes.map(\.id) } == [["c", "a"], ["b"]])
}

@Test func windowDisplayNameRules() {
    func pane(_ id: String, title: String? = nil, pwd: String? = nil, program: ProgramIdentity? = nil) -> BlockSummary {
        BlockSummary(id: id, sessionID: "s", label: "shell", owner: .none, title: title, program: program, pwd: pwd)
    }
    func window(_ label: String?, _ panes: [BlockSummary], focused: String? = "p") -> WindowSummary {
        WindowSummary(id: "w", sessionID: "s", label: label, layout: WindowLayout(root: nil), focusedBlockID: focused, panes: panes)
    }
    let claude = ProgramIdentity(kind: .claude, name: "claude")
    let full = pane("p", title: "Fix the build", pwd: "/Users/me/Projects/trike", program: claude)
    #expect(window("Work", [full]).displayName == "Work")
    #expect(window("Window 1a2b3c4d", [full]).displayName == "Fix the build")
    #expect(window(nil, [full]).displayName == "Fix the build")
    // A prompt title says nothing: the pwd's last component.
    #expect(window(nil, [pane("p", title: "me@mac:~/Projects/trike", pwd: "/Users/me/Projects/trike")]).displayName == "trike")
    #expect(window(nil, [pane("p", pwd: "/")]).displayName == "/")
    #expect(window(nil, [pane("p", program: claude)]).displayName == "claude")
    #expect(window(nil, [pane("p")]).displayName == nil)  // the app shows its localized "Window"
    #expect(window(nil, []).displayName == nil)
    // The focused pane counts; without a known focus, the first.
    let other = pane("q", title: "htop")
    #expect(window(nil, [other, full]).displayName == "Fix the build")
    #expect(window(nil, [other, full], focused: nil).displayName == "htop")
    #expect(window(nil, [other, full], focused: "gone").displayName == "htop")
    // Titles that only look a bit like a prompt are kept.
    #expect(window(nil, [pane("p", title: "ssh me@mac: done")]).displayName == "ssh me@mac: done")
}

@Test func windowStatusIsTheMostUrgentPane() {
    func pane(_ id: String, _ state: ProgramState?) -> BlockSummary {
        BlockSummary(id: id, sessionID: "s", label: "shell", owner: .none, status: state.map { BlockStatus(state: $0, text: id) })
    }
    func status(_ panes: [BlockSummary]) -> BlockStatus? {
        WindowSummary(id: "w", sessionID: "s", label: nil, layout: WindowLayout(root: nil), focusedBlockID: nil, panes: panes).status
    }
    #expect(status([pane("a", nil), pane("b", nil)]) == nil)
    #expect(status([pane("a", .done), pane("b", .working), pane("c", nil)])?.text == "b")
    #expect(status([pane("a", .working), pane("b", .error), pane("c", .blocked)])?.text == "c")
    #expect(status([pane("a", .error), pane("b", .error)])?.text == "a")
}

@Test func processAndPwdEventsAskForAFetch() {
    var model = windowed()
    #expect(
        model.apply(event: blockEvent(1, "a", "process_changed", ["generation": 3, "foreground": ["pid": 9]]))
            == [.fetchProcess(sessionID: "s", blockID: "a")])
    #expect(model.apply(event: blockEvent(2, "b", "pwd_changed", [:])) == [.fetchPwd(sessionID: "s", blockID: "b")])
    // Not from the payload: the block's process is still unknown.
    #expect(model.block(id: "a", me: nil)?.program == ProgramIdentity(kind: .shell, name: "shell"))
    #expect(model.apply(event: blockEvent(3, "ghost", "process_changed", [:])).isEmpty)
}

@Test func processAndPwdResultsFillTheBlock() {
    var model = windowed()
    _ = model.finishProcess(
        blockID: "a",
        result: ["foreground": ["pid": 4, "name": "nvim", "argv0": "nvim"], "ancestors": [], "home": "/Users/me"], seq: 0)
    _ = model.finishPwd(blockID: "a", result: ["pwd": "file://Mac.local/Users/me/My%20Code", "owner": [:]], seq: 0)
    let block = model.block(id: "a", me: nil)
    #expect(block?.program == ProgramIdentity(kind: .vim, name: "nvim"))
    #expect(block?.pwd == "/Users/me/My Code")
    // Without a foreground process the title decides.
    _ = model.finishProcess(blockID: "a", result: ["foreground": nil, "ancestors": []], seq: 1)
    #expect(model.block(id: "a", me: nil)?.program?.kind == .shell)
}

@Test func pwdURLParsing() {
    #expect(DirectoryModel.path(fromPwd: "file://host/Users/me/a%E4%BD%A0") == "/Users/me/a你")
    #expect(DirectoryModel.path(fromPwd: "file:///tmp") == "/tmp")
    #expect(DirectoryModel.path(fromPwd: "/plain/path") == "/plain/path")
    #expect(DirectoryModel.path(fromPwd: "file://host") == nil)
    #expect(DirectoryModel.path(fromPwd: nil) == nil)
    #expect(DirectoryModel.path(fromPwd: "") == nil)
}

@Test func statusAppNamesTheProgramEvenOverSsh() {
    var model = windowed()
    _ = model.finishProcess(blockID: "a", result: ["foreground": ["name": "ssh", "argv0": "ssh"]], seq: 0)
    #expect(model.block(id: "a", me: nil)?.program?.kind == .ssh)
    _ = model.apply(
        event: blockEvent(
            1, "a", "program_status_changed",
            ["id": "", "record": ["state": "working", "app": "claude-code", "effective_app": "claude-code"]]))
    #expect(model.block(id: "a", me: nil)?.program == ProgramIdentity(kind: .claude, name: "claude"))
    // The root record gone: a child record's app still names it.
    _ = model.apply(
        event: blockEvent(2, "a", "program_status_changed", ["id": "child", "record": ["state": "done", "app": "codex"]]))
    _ = model.apply(event: blockEvent(3, "a", "program_status_removed", ["ids": [""]]))
    #expect(model.block(id: "a", me: nil)?.program?.kind == .codex)
    // An idle record doesn't name the program (it may have exited).
    _ = model.apply(
        event: blockEvent(4, "a", "program_status_changed", ["id": "child", "record": ["state": "idle", "app": "codex"]]))
    #expect(model.block(id: "a", me: nil)?.program?.kind == .ssh)
    _ = model.apply(
        event: blockEvent(5, "a", "program_status_changed", ["id": "", "record": ["state": "idle", "app": "claude-code"]]))
    #expect(model.block(id: "a", me: nil)?.program?.kind == .ssh)
}

@Test func processEventHeldDuringAFetchAndStaleResultDropped() {
    var model = windowed()
    model.beginFetch(.process("a"))
    model.beginFetch(.process("a"))
    // Held while fetches are in flight: no second fetch asked for yet.
    #expect(model.apply(event: blockEvent(1, "a", "process_changed", [:])).isEmpty)
    // The newer result (taken after the event) is applied; the event is covered by it.
    #expect(model.finishProcess(blockID: "a", result: ["foreground": ["name": "vim"]], seq: 5).isEmpty)
    #expect(model.block(id: "a", me: nil)?.program?.kind == .vim)
    // The older result, arriving late, is stale: dropped.
    #expect(model.finishProcess(blockID: "a", result: ["foreground": ["name": "zsh"]], seq: 2).isEmpty)
    #expect(model.block(id: "a", me: nil)?.program?.kind == .vim)
    // Holds released: the next event asks at once.
    #expect(model.apply(event: blockEvent(2, "a", "process_changed", [:])) == [.fetchProcess(sessionID: "s", blockID: "a")])
}

@Test func pwdEventNewerThanTheResultAsksAgain() {
    var model = windowed()
    model.beginFetch(.pwd("a"))
    #expect(model.apply(event: blockEvent(1, "a", "pwd_changed", [:])).isEmpty)
    #expect(model.apply(event: blockEvent(2, "a", "pwd_changed", [:])).isEmpty)
    let effects = model.finishPwd(blockID: "a", result: ["pwd": "file://h/old"], seq: 1)
    #expect(effects == [.fetchPwd(sessionID: "s", blockID: "a")])
    #expect(model.block(id: "a", me: nil)?.pwd == "/old")
    // A stale pwd result is dropped.
    _ = model.finishPwd(blockID: "a", result: ["pwd": "file://h/new"], seq: 3)
    _ = model.finishPwd(blockID: "a", result: ["pwd": "file://h/older"], seq: 2)
    #expect(model.block(id: "a", me: nil)?.pwd == "/new")
}

@Test func statusUpdatedAtParsesBothFormsAndTakesTheNewest() throws {
    let iso = ProgramStatus(record: ["state": "working", "updated_at": "2026-12-13T05:10:08.172246+08:00"])
    let isoDate = try #require(iso.updatedAt)
    #expect(abs(isoDate.timeIntervalSince1970 - 1_797_109_808.172) < 0.001)
    let plain = ProgramStatus(record: ["state": "working", "updated_at": "2026-12-13T05:10:08Z"])
    #expect(plain.updatedAt?.timeIntervalSince1970 == 1_797_138_608)
    let millis = ProgramStatus(record: ["state": "done", "updated_at": 1_797_138_609_500])
    #expect(millis.updatedAt?.timeIntervalSince1970 == 1_797_138_609.5)
    #expect(ProgramStatus(record: ["state": "done", "updated_at": "yesterday"]).updatedAt == nil)
    #expect(iso.app == nil)
    #expect(ProgramStatus(record: ["app": "claude-code", "effective_app": "antigravity"]).app == "antigravity")

    let summary = BlockStatus.summarize(["": iso, "x": millis, "y": plain])
    #expect(summary?.state == .working)
    #expect(summary?.updatedAt == millis.updatedAt)
}

@Test func withStatusKeepsEverythingElse() {
    let block = BlockSummary(
        id: "b", sessionID: "s", label: "shell", owner: .other, windowLabel: "W", title: "t",
        status: BlockStatus(state: .working), windowID: "w", program: ProgramIdentity(kind: .git, name: "git"), pwd: "/p")
    let stripped = block.withStatus(nil)
    #expect(stripped.status == nil)
    #expect(stripped.withStatus(block.status) == block)
}

@Test func windowLayoutIsRestrictedToTerminalPanes() throws {
    var model = DirectoryModel()
    _ = model.finishSessions(sessionList(["s"]), seq: 0)
    // web | (a over b), plus a floating web tool and a floating terminal f.
    let tree: JSONValue = [
        "rect": [0, 0, 1, 1],
        "split": [
            "split_id": "s1", "direction": "horizontal", "ratio": 0.5, "before": paneNode("web"),
            "after": [
                "rect": [0, 0, 1, 1],
                "split": [
                    "split_id": "s2", "direction": "vertical", "ratio": 0.5, "before": paneNode("a"),
                    "after": paneNode("b"),
                ],
            ],
        ],
    ]
    let window: JSONValue = [
        "window_id": "w", "label": "W",
        "layers": [
            ["kind": "tiled", "layout": tree, "blocks": [["block_id": "web"], ["block_id": "a"], ["block_id": "b"]]],
            ["kind": "floating", "layout": paneNode("tool"), "blocks": [["block_id": "tool"]]],
            ["kind": "floating", "layout": paneNode("f"), "blocks": [["block_id": "f"]]],
        ],
    ]
    _ = model.finishLayout(
        sessionID: "s", view: view([window]),
        blocks: [
            "blocks": [block("web", creator: "x.web"), block("a"), block("b"), block("tool", creator: "x.tool"), block("f")]
        ], seq: 0)
    let summary = try #require(model.window(sessionID: "s", id: "w", me: nil))
    #expect(summary.layout.tiledBlockIDs == ["a", "b"])
    #expect(summary.layout.floatingBlockIDs == ["f"])
    #expect(
        summary.layout.root
            == .split(id: "s2", direction: .vertical, ratio: 0.5, before: .pane(blockID: "a"), after: .pane(blockID: "b")))
    #expect(summary.panes.map(\.id) == ["a", "b", "f"])
}
