import Foundation
import Testing
import TrikeClient
import TrikeProtocol
@testable import TrikeSession

private let b1 = "block:1"
private let b2 = "block:2"
private let b3 = "block:3"

/// b1 on the left, b2 over b3 on the right.
private let threePanes = WindowLayout(
    root: .split(
        id: "split:1", direction: .horizontal, ratio: 0.5, before: .pane(blockID: b1),
        after: .split(id: "split:2", direction: .vertical, ratio: 0.5, before: .pane(blockID: b2), after: .pane(blockID: b3))))

/// A server for several terminal blocks (120x40 on the Mac, seed "SEED"). `recorder` gets
/// "<method> <block ID>" for the requests that name a block.
private func windowServer(recorder: Recorder, tickets: Recorder) -> FakeControl {
    FakeControl(recorder: Recorder()) { method, payload in
        let blockID = payload["block_id"]?.stringValue ?? payload["block_ids"]?.arrayValue?.first?.stringValue
        if let blockID {
            recorder.append("\(method) \(blockID)")
        }
        switch method {
        case "session.attach":
            return ["client_id": "client:me", "view": [:]]
        case "data.connect":
            tickets.append("t")
            return ["ticket": .string("\(tickets.entries.count)|\(blockID ?? "")")]
        case "com.superlogical.terminal.size":
            return ["columns": 120, "rows": 40, "cell_width_px": 14, "cell_height_px": 28, "owner": "client:mac"]
        case "session.disown_block":
            return ["blocks": [["block_id": .string(blockID ?? "")]]]
        case "com.superlogical.terminal.format":
            return ["content": "SEED"]
        default:
            return [:]
        }
    }
}

/// Opens `FakeStream`s and files them by the block the ticket was for.
private actor WindowData: DataConnecting {
    private(set) var streams: [String: [FakeStream]] = [:]

    func open(ticket: String) async throws -> any DataStream {
        let blockID = String(ticket.split(separator: "|", maxSplits: 1).last ?? "")
        let stream = FakeStream(recorder: Recorder())
        streams[blockID, default: []].append(stream)
        return stream
    }

    func count(_ blockID: String) -> Int { streams[blockID]?.count ?? 0 }
    func last(_ blockID: String) -> FakeStream? { streams[blockID]?.last }
}

@MainActor
private final class WindowRig {
    let recorder = Recorder()
    let registry = GiveBacks()
    let controls: FakeControls
    let data = WindowData()
    /// The latest renderer made for each block.
    var renderers: [String: FakeRenderer] = [:]
    /// Every session made, in order.
    var made: [BlockSession] = []
    var window: WindowSession!

    init() {
        let recorder = self.recorder
        let tickets = Recorder()
        controls = FakeControls { windowServer(recorder: recorder, tickets: tickets) }
        let controls = self.controls
        let data = self.data
        let registry = self.registry
        window = WindowSession(
            sessionID: testSession, windowID: "window:1",
            makeRenderer: { [unowned self] blockID in
                let renderer = FakeRenderer()
                renderer.layout(GridSize(columns: 50, rows: 20))
                self.renderers[blockID] = renderer
                return renderer
            },
            makeSession: { [unowned self] blockID, renderer in
                let session = BlockSession(
                    sessionID: testSession, blockID: blockID, controls: controls, data: data, renderer: renderer,
                    retryDelays: [], stableAfter: .zero, giveBacks: registry)
                self.made.append(session)
                return session
            })
    }

    /// Pushes the snapshot on stream number `stream` (1-based) of each block and waits until every
    /// shown pane is live.
    func goLive(_ blockIDs: [String], stream: Int = 1) async -> Bool {
        for blockID in blockIDs {
            guard await eventually({ await data.count(blockID) == stream }), let last = await data.last(blockID)
            else { return false }
            await last.push(snapshotAndResize)
        }
        return await eventually { blockIDs.allSatisfy { window.panes[$0]?.state == .live } }
    }

    func has(_ entry: String) -> Bool { recorder.entries.contains(entry) }
}

@MainActor
@Test func wholeOpensEveryTiledPane() async throws {
    let rig = WindowRig()
    rig.window.apply(layout: threePanes, mode: .whole)
    #expect(rig.window.mode == .whole)
    #expect(Set(rig.window.panes.keys) == [b1, b2, b3])
    #expect(rig.made.count == 3)
    #expect(rig.window.focusedPane == b1)
    #expect(await rig.goLive([b1, b2, b3]))
    for id in [b1, b2, b3] { #expect(rig.has("session.own_block \(id)")) }
    await rig.window.close()
}

@MainActor
@Test func onPaneCreatedSeesEachNewPaneBeforeItOpens() async throws {
    let rig = WindowRig()
    var seen: [(String, BlockSessionState)] = []
    rig.window.onPaneCreated = { pane in seen.append((pane.blockID, pane.state)) }
    rig.window.apply(layout: threePanes, mode: .single(blockID: b2))
    #expect(seen.map(\.0) == [b2])
    #expect(seen.allSatisfy { $0.1 == .idle })
    // Panes already shown are not made again.
    rig.window.apply(layout: threePanes, mode: .whole)
    #expect(seen.map(\.0) == [b2, b1, b3])
    await rig.window.close()
}

@MainActor
@Test func singleGivesBackTheOthersAndWholeReopensThem() async throws {
    let rig = WindowRig()
    rig.window.apply(layout: threePanes, mode: .whole)
    #expect(await rig.goLive([b1, b2, b3]))
    let kept = try #require(rig.window.panes[b2])
    rig.recorder.clear()

    rig.window.apply(layout: threePanes, mode: .single(blockID: b2))
    #expect(Set(rig.window.panes.keys) == [b2])
    #expect(rig.window.panes[b2] === kept)
    #expect(await eventually { rig.has("session.disown_block \(b1)") && rig.has("session.disown_block \(b3)") })
    #expect(await eventually { rig.registry.isEmpty(blockID: b1) && rig.registry.isEmpty(blockID: b3) })
    #expect(!rig.has("session.disown_block \(b2)"))
    #expect(kept.state == .live)

    rig.window.apply(layout: threePanes, mode: .whole)
    #expect(Set(rig.window.panes.keys) == [b1, b2, b3])
    #expect(rig.window.panes[b2] === kept)
    #expect(rig.made.count == 5)
    #expect(await rig.goLive([b1, b3], stream: 2))
    let entries = rig.recorder.entries
    for id in [b1, b3] {
        let disown = try #require(entries.firstIndex(of: "session.disown_block \(id)"))
        let own = try #require(entries.firstIndex(of: "session.own_block \(id)"))
        #expect(disown < own)
    }
    await rig.window.close()
}

@MainActor
@Test func parkAndUnparkReachEveryPane() async throws {
    let rig = WindowRig()
    rig.window.apply(layout: threePanes, mode: .whole)
    #expect(await rig.goLive([b1, b2, b3]))
    rig.recorder.clear()

    await rig.window.park()
    for id in [b1, b2, b3] {
        #expect(rig.window.panes[id]?.state == .parked)
        #expect(rig.has("session.disown_block \(id)"))
    }

    rig.recorder.clear()
    rig.window.unpark()
    #expect(await eventually { rig.window.panes.values.allSatisfy { $0.state == .live } })
    for id in [b1, b2, b3] {
        #expect(rig.has("session.own_block \(id)"))
        #expect(await rig.data.count(id) == 1)  // same streams
    }
    await rig.window.close()
}

@MainActor
@Test func closeGivesEveryPaneBack() async throws {
    let rig = WindowRig()
    rig.window.apply(layout: threePanes, mode: .whole)
    #expect(await rig.goLive([b1, b2, b3]))
    let sessions = rig.window.panes
    rig.recorder.clear()

    await rig.window.close()
    #expect(rig.window.panes.isEmpty)
    #expect(rig.window.focusedPane == nil)
    for id in [b1, b2, b3] {
        #expect(rig.has("session.disown_block \(id)"))
        #expect(rig.has("com.superlogical.terminal.resize \(id)"))  // back to the Mac's size
        #expect(sessions[id]?.state == .suspended)
        #expect(rig.registry.isEmpty(blockID: id))
    }

    #expect(rig.window.mode == .none)

    rig.window.apply(layout: threePanes, mode: .whole)  // closed for good
    #expect(rig.window.panes.isEmpty)
    await rig.window.close()  // a second close is harmless
}

@MainActor
@Test func releaseGivesOnePaneBackAndKeepsItOutUntilTheLayoutDropsIt() async throws {
    let rig = WindowRig()
    rig.window.apply(layout: threePanes, mode: .whole)
    #expect(await rig.goLive([b1, b2, b3]))
    rig.window.focusedPane = b2
    let released = try #require(rig.window.panes[b2])
    rig.recorder.clear()

    await rig.window.release(blockID: b2)
    #expect(Set(rig.window.panes.keys) == [b1, b3])
    #expect(released.state == .suspended)
    #expect(rig.has("session.disown_block \(b2)"))
    #expect(rig.has("com.superlogical.terminal.resize \(b2)"))  // back to the Mac's size
    #expect(!rig.has("session.disown_block \(b1)") && !rig.has("session.disown_block \(b3)"))
    #expect(rig.window.focusedPane == b3)  // the next pane in the layout
    #expect(rig.window.released == [b2])

    // The same layout again (a size change before the close shows in the lists): not reopened.
    rig.window.apply(layout: threePanes, mode: .whole)
    #expect(Set(rig.window.panes.keys) == [b1, b3])
    #expect(rig.made.count == 3)

    // The layout without it: forgotten.
    let twoPanes = WindowLayout(
        root: .split(id: "split:1", direction: .horizontal, ratio: 0.5, before: .pane(blockID: b1), after: .pane(blockID: b3)))
    rig.window.apply(layout: twoPanes, mode: .whole)
    #expect(rig.window.released.isEmpty)
    await rig.window.close()
}

@MainActor
@Test func readmitShowsAReleasedPaneAgain() async throws {
    let rig = WindowRig()
    rig.window.apply(layout: threePanes, mode: .single(blockID: b1))
    #expect(await rig.goLive([b1]))

    await rig.window.release(blockID: b1)
    #expect(rig.window.panes.isEmpty)
    #expect(rig.window.focusedPane == b2)  // the page shows b2 next

    rig.window.readmit(blockID: b1)
    #expect(rig.window.released.isEmpty)
    #expect(Set(rig.window.panes.keys) == [b1])  // the mode still shows b1
    #expect(rig.made.count == 2)
    await rig.window.close()
}

@MainActor
@Test func panesShownWhileParkedOpenOnUnpark() async throws {
    let rig = WindowRig()
    rig.window.apply(layout: threePanes, mode: .single(blockID: b1))
    #expect(await rig.goLive([b1]))
    await rig.window.park()
    rig.recorder.clear()

    rig.window.apply(layout: threePanes, mode: .whole)  // in the background: made, not opened
    #expect(Set(rig.window.panes.keys) == [b1, b2, b3])
    try await Task.sleep(for: .milliseconds(50))
    for id in [b2, b3] {
        #expect(rig.window.panes[id]?.state == .idle)
        #expect(!rig.has("session.own_block \(id)"))
        #expect(await rig.data.count(id) == 0)
    }
    #expect(rig.window.panes[b1]?.state == .parked)

    rig.window.unpark()
    #expect(await rig.goLive([b2, b3]))
    #expect(await eventually { rig.window.panes[b1]?.state == .live })
    for id in [b1, b2, b3] { #expect(rig.has("session.own_block \(id)")) }
    await rig.window.close()
}

@MainActor
@Test func closeRightAfterHidingWaitsForTheHiddenGiveBack() async throws {
    let rig = WindowRig()
    rig.window.apply(layout: threePanes, mode: .whole)
    #expect(await rig.goLive([b1, b2, b3]))
    rig.recorder.clear()

    rig.window.apply(layout: threePanes, mode: .single(blockID: b2))
    await rig.window.close()
    for id in [b1, b2, b3] {
        #expect(rig.has("session.disown_block \(id)"))
        #expect(rig.registry.isEmpty(blockID: id))
    }
}

@MainActor
@Test func rapidModeChangesLeaveOneOwnerPerBlock() async throws {
    let rig = WindowRig()
    rig.window.apply(layout: threePanes, mode: .whole)
    #expect(await rig.goLive([b1, b2, b3]))
    let first = rig.window.panes
    rig.recorder.clear()

    rig.window.apply(layout: threePanes, mode: .single(blockID: b2))
    rig.window.apply(layout: threePanes, mode: .whole)
    #expect(rig.made.count == 5)
    #expect(await rig.goLive([b1, b3], stream: 2))
    #expect(await eventually { rig.registry.isEmpty(blockID: b1) && rig.registry.isEmpty(blockID: b3) })

    #expect(rig.window.panes[b2] === first[b2])
    for id in [b1, b3] {
        #expect(rig.window.panes[id] !== first[id])
        #expect(first[id]?.state == .suspended)
        // Exactly one live session per block, and the old one's disown came before the new own.
        #expect(rig.made.filter { $0.blockID == id && $0.state == .live }.count == 1)
        let entries = rig.recorder.entries
        let disowns = entries.indices.filter { entries[$0] == "session.disown_block \(id)" }
        let owns = entries.indices.filter { entries[$0] == "session.own_block \(id)" }
        #expect(disowns.count == 1 && owns.count == 1)
        if let disown = disowns.first, let own = owns.first { #expect(disown < own) }
    }
    #expect(rig.made.filter { $0.blockID == b2 && $0.state == .live }.count == 1)
    await rig.window.close()
}

@MainActor
@Test func focusedPaneFallsBackWhenHidden() async throws {
    let rig = WindowRig()
    rig.window.apply(layout: threePanes, mode: .whole)
    rig.window.focusedPane = b3
    rig.window.apply(layout: threePanes, mode: .whole)
    #expect(rig.window.focusedPane == b3)
    rig.window.apply(layout: threePanes, mode: .single(blockID: b3))
    #expect(rig.window.focusedPane == b3)
    rig.window.apply(layout: threePanes, mode: .single(blockID: b2))
    #expect(rig.window.focusedPane == b2)
    rig.window.apply(layout: threePanes, mode: .whole)
    #expect(rig.window.focusedPane == b2)

    // A layout without b2 (closed on the Mac): the first remaining pane.
    let twoPanes = WindowLayout(
        root: .split(id: "split:1", direction: .horizontal, ratio: 0.5, before: .pane(blockID: b1), after: .pane(blockID: b3)))
    rig.window.apply(layout: twoPanes, mode: .whole)
    #expect(rig.window.focusedPane == b1)
    #expect(Set(rig.window.panes.keys) == [b1, b3])

    rig.window.apply(layout: twoPanes, mode: .none)
    #expect(rig.window.focusedPane == nil)
    #expect(rig.window.panes.isEmpty)
    await rig.window.close()
}

// MARK: DebouncedSizes

private func size(_ columns: Int) -> GridSize { GridSize(columns: columns, rows: 20) }

@MainActor
@Test func debouncedSizesPassTheFirstAtOnceAndABurstsLast() async throws {
    let sleeper = ManualSleeper()
    let (upstream, sink) = AsyncStream.makeStream(of: GridSize.self)
    let debounced = DebouncedSizes(upstream: upstream, quiet: .milliseconds(250), sleep: sleeper.sleep)
    var sizes = debounced.sizes.makeAsyncIterator()

    sink.yield(GridSize(columns: 0, rows: 0))  // not laid out yet: dropped
    sink.yield(GridSize(columns: 80, rows: 0))
    sink.yield(size(80))
    #expect(await sizes.next() == size(80))  // no sleep fired: immediate
    #expect(sleeper.pending == 0)

    // A burst: one wait each, and only the last size comes out once they end.
    sink.yield(size(70))
    sink.yield(size(60))
    sink.yield(size(50))
    #expect(await eventually { sleeper.pending == 3 })
    sleeper.fireAll()
    #expect(await sizes.next() == size(50))

    // Two sizes apart from each other both pass.
    sink.yield(size(40))
    #expect(await eventually { sleeper.pending == 1 })
    sleeper.fireAll()
    #expect(await sizes.next() == size(40))
    sink.yield(size(30))
    #expect(await eventually { sleeper.pending == 1 })
    sleeper.fireAll()
    #expect(await sizes.next() == size(30))

    sink.finish()
    #expect(await sizes.next() == nil)
}

@MainActor
@Test func debouncedSizesPassAWaitingSizeWhenTheUpstreamEnds() async throws {
    let sleeper = ManualSleeper()
    let (upstream, sink) = AsyncStream.makeStream(of: GridSize.self)
    let debounced = DebouncedSizes(upstream: upstream, quiet: .milliseconds(250), sleep: sleeper.sleep)
    var sizes = debounced.sizes.makeAsyncIterator()

    sink.yield(size(80))
    #expect(await sizes.next() == size(80))
    sink.yield(size(60))
    #expect(await eventually { sleeper.pending == 1 })
    sink.finish()
    #expect(await sizes.next() == size(60))
    #expect(await sizes.next() == nil)
    sleeper.fireAll()  // the old wait ends: nothing more
}
