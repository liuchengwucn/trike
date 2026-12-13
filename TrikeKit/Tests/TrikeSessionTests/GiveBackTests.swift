import Testing
import TrikeClient
@testable import TrikeSession

/// Two pages for the same block on one control connection: the second is opened while the first
/// is still giving the block back.
@MainActor
private struct TwoPages {
    let recorder = Recorder()
    let script = ServerScript()
    let registry = GiveBacks()
    let controls: FakeControls
    let data: FakeData
    let first: BlockSession
    let second: BlockSession
    let firstRenderer = FakeRenderer()
    let secondRenderer = FakeRenderer()

    init(giveBackDeadline: Duration = .seconds(3)) {
        let recorder = self.recorder
        let script = self.script
        let tickets = Recorder()
        controls = FakeControls { blockServer(recorder: recorder, tickets: tickets, before: script.before) }
        data = FakeData(recorder: recorder)
        first = BlockSession(
            sessionID: testSession, blockID: testBlock, controls: controls, data: data, renderer: firstRenderer,
            retryDelays: [], stableAfter: .zero, giveBackDeadline: giveBackDeadline, giveBacks: registry)
        second = BlockSession(
            sessionID: testSession, blockID: testBlock, controls: controls, data: data, renderer: secondRenderer,
            retryDelays: [], stableAfter: .zero, giveBackDeadline: giveBackDeadline, giveBacks: registry)
    }

    func open(_ session: BlockSession, _ renderer: FakeRenderer, streams count: Int) async -> Bool {
        session.open()
        renderer.layout(GridSize(columns: 50, rows: 20))
        guard await eventually({ await data.streams.count == count }), let stream = await data.last else { return false }
        await stream.push(snapshotAndResize)
        return await eventually { session.state == .live }
    }
}

@MainActor
@Test func aNewPageWaitsForTheOldPagesGiveBack() async throws {
    let pages = TwoPages()
    #expect(await pages.open(pages.first, pages.firstRenderer, streams: 1))
    pages.recorder.clear()

    let disown = pages.script.hold("session.disown_block")
    let closing = Task { await pages.first.close() }
    #expect(await eventually { pages.recorder.entries.contains("session.disown_block") })

    pages.second.open()
    pages.secondRenderer.layout(GridSize(columns: 50, rows: 20))
    #expect(await eventually { pages.second.state == .sizing })
    try await Task.sleep(for: .milliseconds(100))
    #expect(!pages.recorder.entries.contains("session.own_block"))

    await disown.open()
    #expect(await eventually { pages.recorder.entries.contains("session.own_block") })
    let entries = pages.recorder.entries
    let disownAt = try #require(entries.firstIndex(of: "session.disown_block"))
    let resizeBackAt = try #require(entries.firstIndex(of: "resize 120x40"))
    let ownAt = try #require(entries.firstIndex(of: "session.own_block"))
    #expect(disownAt < resizeBackAt && resizeBackAt < ownAt)

    await closing.value
    guard await eventually({ await pages.data.streams.count == 2 }), let stream = await pages.data.last else {
        Issue.record("no second stream")
        return
    }
    await stream.push(snapshotAndResize)
    #expect(await eventually { pages.second.state == .live })
    #expect(pages.registry.isEmpty(blockID: testBlock))
    await pages.second.close()
    #expect(pages.registry.isEmpty(blockID: testBlock))
}

@MainActor
@Test func aNewPageTakesTheBlockIfTheOldGiveBackHangs() async throws {
    let pages = TwoPages(giveBackDeadline: .milliseconds(200))
    #expect(await pages.open(pages.first, pages.firstRenderer, streams: 1))
    pages.recorder.clear()

    let disown = pages.script.hold("session.disown_block")
    await pages.first.close()  // returns after the deadline; the disown is still held
    #expect(!pages.registry.isEmpty(blockID: testBlock))

    #expect(await pages.open(pages.second, pages.secondRenderer, streams: 2))
    #expect(pages.recorder.entries.contains("session.own_block"))
    await disown.open()
    #expect(await eventually { pages.registry.isEmpty(blockID: testBlock) })
}
