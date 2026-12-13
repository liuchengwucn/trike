import Foundation
import Testing
import TrikeClient
import TrikeProtocol
@testable import TrikeSession

private let macTakesOver = rexMessage(#"{"type":"resize","cols":215,"rows":67,"owner":"client:mac"}"#)

@MainActor
@Test func parkGivesBackKeepsStream() async throws {
    let h = Harness()
    #expect(!h.session.hasSeeded)
    let stream = try #require(await h.goLive())
    #expect(h.session.hasSeeded)
    h.recorder.clear()
    await h.session.park()
    #expect(h.session.state == .parked)
    #expect(h.recorder.entries == ["session.disown_block", "resize 120x40"])
    #expect(!h.recorder.entries.contains("data.close"))

    await stream.push(Array("bg".utf8))  // output still reaches the renderer
    #expect(await eventually { h.renderer.fed == Array("bg".utf8) })

    h.recorder.clear()
    await stream.push(macTakesOver)  // the Mac owns it now: no take-over check, no banner
    #expect(await eventually { await stream.hasProcessed(3) })
    try await Task.sleep(for: .milliseconds(50))
    #expect(!h.recorder.entries.contains("com.superlogical.terminal.size"))
    #expect(!h.session.takenOver)
    #expect(h.session.state == .parked)
}

@MainActor
@Test func unparkRetakesAndSeeds() async throws {
    let h = Harness()
    _ = try #require(await h.goLive())
    await h.session.park()
    h.recorder.clear()
    h.session.unpark()
    #expect(h.session.state == .seeding)
    #expect(await eventually { h.renderer.screens.count == 2 && h.session.state == .live })
    #expect(h.recorder.entries.contains("session.own_block"))
    #expect(h.recorder.entries.contains("resize 50x20"))
    #expect(await h.data.streams.count == 1)
    #expect(await h.controls.connects == 1)
}

@MainActor
@Test func streamDiesWhileParked() async throws {
    let h = Harness()
    let stream = try #require(await h.goLive())
    await h.session.park()
    h.recorder.clear()
    await stream.end(code: 0)
    try await Task.sleep(for: .milliseconds(100))
    #expect(!h.recorder.entries.contains("data.resume"))  // nothing is retried in the background
    #expect(h.session.state == .parked)

    h.session.unpark()
    #expect(await eventually { h.renderer.screens.count == 2 && h.session.state == .live })
    let entries = h.recorder.entries
    let resume = try #require(entries.firstIndex(of: "data.resume"))
    let own = try #require(entries.firstIndex(of: "session.own_block"))
    #expect(resume < own)
    #expect(await h.data.streams.count == 1)
}

@MainActor
@Test func suspendAfterPark() async throws {
    let h = Harness()
    _ = try #require(await h.goLive())
    await h.session.park()
    h.recorder.clear()
    await h.session.suspend()
    #expect(h.recorder.entries.contains("data.close"))
    #expect(!h.recorder.entries.contains("session.disown_block"))  // given back already
    #expect(h.session.state == .suspended)
}

@MainActor
@Test func giveBackDeadline() async throws {
    let script = ServerScript()
    let h = Harness(giveBackDeadline: .milliseconds(200), before: script.before)
    _ = try #require(await h.goLive())
    let disownGate = script.hold("session.disown_block")
    let start = ContinuousClock.now
    await h.session.park()
    #expect(ContinuousClock.now - start < .seconds(1))
    #expect(h.session.state == .parked)
    #expect(h.recorder.entries.contains("session.disown_block"))

    // Unparking waits for the give-back still in flight before it takes the block again.
    h.recorder.clear()
    h.session.unpark()
    try await Task.sleep(for: .milliseconds(50))
    #expect(!h.recorder.entries.contains("session.own_block"))
    await disownGate.open()
    #expect(await eventually { h.renderer.screens.count == 2 && h.session.state == .live })
    let entries = h.recorder.entries
    let restore = try #require(entries.firstIndex(of: "resize 120x40"))
    let own = try #require(entries.firstIndex(of: "session.own_block"))
    #expect(restore < own)
}

@MainActor
@Test func noResizeDuringTakeOverCheck() async throws {
    let script = ServerScript()
    let h = Harness(before: script.before)
    let stream = try #require(await h.goLive())
    let sizeGate = script.hold("com.superlogical.terminal.size")
    await stream.push(macTakesOver)
    #expect(await eventually { h.recorder.entries.last == "com.superlogical.terminal.size" })
    h.renderer.layout(GridSize(columns: 40, rows: 20))
    try await Task.sleep(for: .milliseconds(300))  // past the 200 ms debounce
    #expect(!h.recorder.entries.contains("resize 40x20"))

    await sizeGate.open()  // the Mac has it: taken over, and still no resize
    #expect(await eventually { h.session.takenOver })
    try await Task.sleep(for: .milliseconds(300))
    #expect(!h.recorder.entries.contains("resize 40x20"))
}

@MainActor
@Test func aFailureWhileParkedWaitsForUnpark() async throws {
    let h = Harness()
    let stream = try #require(await h.goLive())
    await h.session.park()
    await stream.end(code: notResumable)
    #expect(await eventually { if case .disconnected(_, retrying: false) = h.session.state { true } else { false } })
    h.session.networkChanged()  // still in the background: no retry
    try await Task.sleep(for: .milliseconds(50))
    #expect(await h.data.streams.count == 1)

    h.session.unpark()
    _ = try #require(await h.goLiveAgain(streams: 2))
    #expect(h.renderer.screens.count == 2)
}

@MainActor
@Test func parkingTwiceStaysParked() async throws {
    // Background → foreground → background again before `unpark()` ran: still parked, the block
    // given back once, and `unpark()` still brings it back.
    let h = Harness()
    _ = try #require(await h.goLive())
    h.recorder.clear()
    await h.session.park()
    await h.session.park()
    #expect(h.session.state == .parked)
    #expect(h.recorder.entries.filter { $0 == "session.disown_block" }.count == 1)
    #expect(!h.recorder.entries.contains("data.close"))

    h.session.unpark()
    #expect(await eventually { h.renderer.screens.count == 2 && h.session.state == .live })
    #expect(await h.data.streams.count == 1)
}
