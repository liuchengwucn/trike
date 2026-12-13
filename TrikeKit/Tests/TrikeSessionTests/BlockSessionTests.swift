import Foundation
import Testing
import TrikeClient
import TrikeProtocol
@testable import TrikeSession

@MainActor
@Test func connectsSizesAndSeeds() async throws {
    let h = Harness()
    let stream = try #require(await h.goLive())
    #expect(
        h.recorder.entries == [
            "session.attach", "data.connect", "com.superlogical.terminal.size", "session.own_block", "resize 50x20",
            "data.open ticket-1", "com.superlogical.terminal.format",
        ])
    #expect(h.renderer.screens == [Array("SEED".utf8)])

    await stream.push(Array("hello".utf8) + rexMessage(##"{"type":"theme","background":"#000000"}"##))
    #expect(await eventually { h.renderer.fed == Array("hello".utf8) && h.renderer.themes.count == 2 })
    #expect(h.renderer.themes == [RexTheme(), RexTheme(background: "#000000")])  // defaults at the seed, then the message

    await stream.push(rexMessage(#"{"type":"child_exited","exit_code":3}"#))
    #expect(await eventually { h.session.exitCode == 3 })
}

@MainActor
@Test func seedBDropsVTThatArrivesDuringFormat() async throws {
    let h = Harness(holdFormat: true)
    h.session.open()
    h.renderer.layout(GridSize(columns: 50, rows: 20))
    #expect(await eventually { await h.data.streams.count == 1 })
    let stream = try #require(await h.data.last)
    await stream.push(snapshotAndResize)
    #expect(await eventually { h.recorder.entries.contains("com.superlogical.terminal.format") })
    await stream.push(Array("during".utf8))
    #expect(await eventually { await stream.hasProcessed(2) })
    #expect(h.session.state == .seeding)

    await h.gate.open()
    #expect(await eventually { h.session.state == .live })
    await stream.push(Array("after".utf8))
    #expect(await eventually { h.renderer.fed == Array("after".utf8) })
    #expect(h.renderer.screens == [Array("SEED".utf8)])
}

@MainActor
@Test func dropsRepliesAndSendsKeys() async throws {
    let h = Harness()
    _ = try #require(await h.goLive())
    h.recorder.clear()
    h.renderer.type("\u{1B}[?62;22c")  // DA1 reply: dropped
    h.renderer.type("ls\r")
    #expect(await eventually { h.recorder.entries.contains(#"write "ls\r""#) })
    h.session.sendText("a\nb", submit: true)
    #expect(await eventually { h.recorder.entries.contains(#"write "a\rb\r""#) })  // the seed has no bracketed paste
    #expect(!h.recorder.entries.contains { $0.contains("62;22c") })
}

@MainActor
@Test func resizesFollowTheRendererAfterDebounce() async throws {
    let h = Harness()
    _ = try #require(await h.goLive())
    h.recorder.clear()
    h.renderer.layout(GridSize(columns: 50, rows: 12))  // keyboard up
    #expect(await eventually(timeout: .seconds(3)) { h.recorder.entries == ["resize 50x12"] })
}

@MainActor
@Test func reconnectsFromScratchAfterADropRESUMECannotContinue() async throws {
    let h = Harness()
    let first = try #require(await h.goLive())
    h.recorder.clear()
    await first.failNextResume(with: DataRejected(code: 0x03))  // bytes were lost on the way
    await first.end(code: 1006)
    #expect(await eventually { await h.data.streams.count == 2 })
    let second = try #require(await h.data.last)
    await second.push(snapshotAndResize)
    #expect(await eventually { h.session.state == .live })
    #expect(h.renderer.screens.count == 2)
    // The control connection is kept: closing it would end the client (and its token).
    #expect(await h.controls.disconnects == 0)
    // Re-take without asking terminal.size again (it would report our own size now).
    #expect(!h.recorder.entries.contains("com.superlogical.terminal.size"))
    #expect(h.recorder.entries.contains("data.open ticket-2"))
}

@MainActor
@Test func keepsRetryingWithABackoffUntilASeed() async throws {
    // Backoff 0, then 10 s from the second failure on.
    let h = Harness(retryDelays: [.zero, .seconds(10)])
    let first = try #require(await h.goLive())
    await first.end(code: notResumable)
    #expect(await eventually { await h.data.streams.count == 2 })  // the first retry: at once
    await h.data.last?.end(code: notResumable)  // fails again before going live
    #expect(await eventually { h.session.state == .disconnected(reason: "data connection closed (code 1012)", retrying: true) })
    try await Task.sleep(for: .milliseconds(100))
    #expect(await h.data.streams.count == 2)  // waiting out the 10 s step, still "retrying"

    // The network came back: now, and the backoff starts over.
    h.session.networkChanged()
    _ = try #require(await h.goLiveAgain(streams: 3))
    // A seed resets the backoff: the next failure is retried at once again.
    await h.data.last?.end(code: notResumable)
    #expect(await eventually { await h.data.streams.count == 4 })
}

@MainActor
@Test func neverStopsRetrying() async throws {
    let h = Harness(retryDelays: [.zero])
    _ = try #require(await h.goLive())
    for round in 2...6 {
        await h.data.last?.end(code: notResumable)
        #expect(await eventually { await h.data.streams.count == round })
    }
    _ = try #require(await h.goLiveAgain(streams: 6))
}

@MainActor
@Test func networkChangedOnlyActsWhileDisconnected() async throws {
    let h = Harness(retryDelays: [.seconds(10)])
    _ = try #require(await h.goLive())
    h.session.networkChanged()  // live: nothing to do
    try await Task.sleep(for: .milliseconds(50))
    #expect(await h.data.streams.count == 1)

    await h.session.suspend()
    h.session.networkChanged()  // suspended (background): no retry either
    try await Task.sleep(for: .milliseconds(50))
    #expect(await h.data.streams.count == 1)
    #expect(h.session.state == .suspended)
}

@MainActor
@Test func backoffRetriesDoNotTakeABlockThatWasTakenOver() async throws {
    let h = Harness(retryDelays: [.seconds(10)])
    let first = try #require(await h.goLive())
    await first.push(rexMessage(#"{"type":"resize","cols":215,"rows":67,"owner":"client:mac"}"#))
    #expect(await eventually { h.session.takenOver })
    h.recorder.clear()
    await first.end(code: notResumable)
    #expect(await eventually { h.session.state == .disconnected(reason: "data connection closed (code 1012)", retrying: true) })
    h.session.networkChanged()
    _ = try #require(await h.goLiveAgain(streams: 2))
    #expect(h.session.takenOver)
    #expect(!h.recorder.entries.contains("session.own_block"))
}

@MainActor
@Test func blockClosedEndsTheSession() async throws {
    let h = Harness()
    let stream = try #require(await h.goLive())
    await stream.end(code: 4000)
    #expect(await eventually { h.session.state == .blockClosed })
    try await Task.sleep(for: .milliseconds(50))
    #expect(await h.data.streams.count == 1)
}

@MainActor
@Test func staleTicketIsReplacedOnce() async throws {
    let h = Harness(rejectFirst: 0x01)
    _ = try #require(await h.goLive())
    #expect(h.recorder.entries.contains("data.open ticket-1"))
    #expect(h.recorder.entries.contains("data.open ticket-2"))
}

@MainActor
@Test func suspendDisownsRestoresThenCloses() async throws {
    let h = Harness()
    _ = try #require(await h.goLive())
    h.recorder.clear()
    await h.session.suspend()
    #expect(h.recorder.entries == ["session.disown_block", "resize 120x40", "data.close"])
    #expect(h.session.state == .suspended)

    // Back to the foreground: a new ticket, a new seed.
    h.session.reconnect()
    #expect(await eventually { await h.data.streams.count == 2 })
    let stream = try #require(await h.data.last)
    await stream.push(snapshotAndResize)
    #expect(await eventually { h.session.state == .live })
    #expect(h.renderer.screens.count == 2)
}

@MainActor
@Test func suspendLeavesSizeWhenSomeoneElseOwns() async throws {
    let h = Harness(ownerAfterDisown: "client:mac")
    _ = try #require(await h.goLive())
    h.recorder.clear()
    await h.session.close()
    #expect(h.recorder.entries == ["session.disown_block", "data.close"])
    h.session.reconnect()  // closed for good
    try await Task.sleep(for: .milliseconds(50))
    #expect(await h.data.streams.count == 1)
}

@MainActor
@Test func openTwiceStartsOnce() async throws {
    let h = Harness()
    h.session.open()
    _ = try #require(await h.goLive())  // opens again
    h.recorder.clear()
    h.renderer.type("a")
    #expect(await eventually { h.recorder.entries.contains(#"write "a""#) })
    try await Task.sleep(for: .milliseconds(50))
    #expect(h.recorder.entries == [#"write "a""#])
    #expect(await h.data.streams.count == 1)
}

// MARK: grid changes while connecting

@MainActor
@Test func sizeChangeDuringTakeIsSentOnceConnected() async throws {
    let script = ServerScript()
    let ownGate = script.hold("session.own_block")
    let h = Harness(before: script.before)
    h.session.open()
    h.renderer.layout(GridSize(columns: 50, rows: 40))
    #expect(await eventually { h.recorder.entries.contains("session.own_block") })
    h.renderer.layout(GridSize(columns: 50, rows: 20))  // the keyboard comes up meanwhile
    try await Task.sleep(for: .milliseconds(20))
    await ownGate.open()
    _ = try #require(await h.goLiveAgain(streams: 1))
    #expect(await eventually(timeout: .seconds(3)) { h.recorder.entries.contains("resize 50x20") })
    #expect(h.recorder.entries.filter { $0.hasPrefix("resize") } == ["resize 50x40", "resize 50x20"])
}

// MARK: suspend / close at every stage

@MainActor
@Test func reconnectThenSuspendInTheSameTurnStaysSuspended() async throws {
    let h = Harness()
    _ = try #require(await h.goLive())
    await h.session.suspend()
    h.session.reconnect()
    await h.session.suspend()  // back to the background right away
    try await Task.sleep(for: .milliseconds(100))
    #expect(await h.data.streams.count == 1)
    #expect(h.session.state == .suspended)
}

@MainActor
@Test func openThenCloseInTheSameTurn() async throws {
    let h = Harness()
    h.session.open()
    await h.session.close()
    h.renderer.layout(GridSize(columns: 50, rows: 20))
    try await Task.sleep(for: .milliseconds(100))
    #expect(h.session.state == .suspended)
    #expect(await h.data.streams.isEmpty)
    #expect(!h.recorder.entries.contains("session.own_block"))
}

@MainActor
@Test func suspendWhileConnecting() async throws {
    let script = ServerScript()
    let attachGate = script.hold("session.attach")
    let h = Harness(before: script.before)
    h.session.open()
    h.renderer.layout(GridSize(columns: 50, rows: 20))
    #expect(await eventually { h.recorder.entries.contains("session.attach") })
    #expect(h.session.state == .connecting)
    await h.session.suspend()
    #expect(h.session.state == .suspended)
    await attachGate.open()
    try await Task.sleep(for: .milliseconds(50))
    #expect(h.recorder.entries == ["session.attach"])
    #expect(h.session.state == .suspended)

    h.session.reconnect()
    _ = try #require(await h.goLiveAgain(streams: 1))
}

@MainActor
@Test func suspendWhileWaitingForTheFirstLayout() async throws {
    let h = Harness()
    h.session.open()
    #expect(await eventually { h.session.state == .sizing })
    await h.session.suspend()
    #expect(h.session.state == .suspended)
    h.renderer.layout(GridSize(columns: 50, rows: 20))
    try await Task.sleep(for: .milliseconds(50))
    #expect(h.recorder.entries == ["session.attach", "data.connect"])
    #expect(await h.data.streams.isEmpty)
}

@MainActor
@Test func closeWhileSeeding() async throws {
    let h = Harness(holdFormat: true)
    h.session.open()
    h.renderer.layout(GridSize(columns: 50, rows: 20))
    #expect(await eventually { await h.data.streams.count == 1 })
    await h.data.last?.push(snapshotAndResize)
    #expect(await eventually { h.recorder.entries.contains("com.superlogical.terminal.format") })
    h.recorder.clear()
    await h.session.close()
    #expect(h.recorder.entries == ["session.disown_block", "resize 120x40", "data.close"])
    await h.gate.open()
    try await Task.sleep(for: .milliseconds(50))
    #expect(h.session.state == .suspended)
    #expect(h.renderer.screens.isEmpty)
}

@MainActor
@Test func closeBeforeTheFirstLayoutFreesTheSession() async throws {
    weak var weakSession: BlockSession?
    do {
        let h = Harness()
        weakSession = h.session
        h.session.open()
        #expect(await eventually { h.session.state == .sizing })
        await h.session.close()
    }
    #expect(await eventually { weakSession == nil })
}

@MainActor
@Test func reconnectDuringAGiveBackKeepsTheMacSize() async throws {
    let recorder = Recorder()
    let tickets = Recorder()
    let block = BlockSize()
    let disownGate = Gate(closed: true)
    let controls = FakeControls {
        FakeControl(recorder: recorder) { method, payload in
            switch method {
            case "data.connect":
                tickets.append("t")
                return ["ticket": .string("ticket-\(tickets.entries.count)")]
            case "com.superlogical.terminal.size":
                return ["columns": .int(block.size.columns), "rows": .int(block.size.rows)]
            case "com.superlogical.terminal.resize":
                block.size = GridSize(
                    columns: payload["args"]?["columns"]?.intValue ?? -1, rows: payload["args"]?["rows"]?.intValue ?? -1)
                return [:]
            case "session.disown_block":
                if block.holdDisown { await disownGate.wait() }
                return ["blocks": [["block_id": .string(testBlock)]]]
            case "com.superlogical.terminal.format":
                return ["content": "SEED"]
            default:
                return [:]
            }
        }
    }
    let data = FakeData(recorder: recorder)
    let renderer = FakeRenderer()
    let session = BlockSession(
        sessionID: testSession, blockID: testBlock, controls: controls, data: data, renderer: renderer,
        retryDelays: [.zero], stableAfter: .zero)
    session.open()
    renderer.layout(GridSize(columns: 50, rows: 20))
    #expect(await eventually { await data.streams.count == 1 })
    await data.last?.push(snapshotAndResize)
    #expect(await eventually { session.state == .live })
    #expect(block.size == GridSize(columns: 50, rows: 20))

    block.holdDisown = true
    let background = Task { await session.suspend() }
    #expect(await eventually { recorder.entries.contains("session.disown_block") })
    session.reconnect()  // back to the foreground before the give-back finished
    try await Task.sleep(for: .milliseconds(50))
    #expect(recorder.entries.filter { $0 == "session.own_block" }.count == 1)  // waits for the give-back
    await disownGate.open()
    await background.value
    #expect(await eventually { await data.streams.count == 2 })
    await data.last?.push(snapshotAndResize)
    #expect(await eventually { session.state == .live })
    #expect(block.size == GridSize(columns: 50, rows: 20))

    block.holdDisown = false
    await session.suspend()
    #expect(block.size == GridSize(columns: 120, rows: 40))
}

/// The block's size on a fake server that applies resizes.
final class BlockSize: @unchecked Sendable {
    private let lock = NSLock()
    private var value = GridSize(columns: 120, rows: 40)
    private var hold = false
    var size: GridSize {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
    var holdDisown: Bool {
        get { lock.withLock { hold } }
        set { lock.withLock { hold = newValue } }
    }
}

// MARK: failures

@MainActor
@Test func aSeedThatArrivesAfterTheStreamEndedIsIgnored() async throws {
    let h = Harness(holdFormat: true, retryDelay: .milliseconds(300))
    h.session.open()
    h.renderer.layout(GridSize(columns: 50, rows: 20))
    #expect(await eventually { await h.data.streams.count == 1 })
    await h.data.last?.push(snapshotAndResize)
    #expect(await eventually { h.recorder.entries.contains("com.superlogical.terminal.format") })
    await h.data.last?.end(code: notResumable)
    #expect(await eventually { if case .disconnected(_, true) = h.session.state { true } else { false } })
    await h.gate.open()  // the old format answers during the retry delay
    try await Task.sleep(for: .milliseconds(50))
    #expect(h.session.state == .disconnected(reason: "data connection closed (code 1012)", retrying: true))
    #expect(h.renderer.screens.isEmpty)
    _ = try #require(await h.goLiveAgain(streams: 2))
    #expect(h.renderer.screens.count == 1)
}

@MainActor
@Test func aSeedTheServerRejectsStopsUntilReconnectAndKeepsTheControlConnection() async throws {
    let script = ServerScript()
    script.failNext("com.superlogical.terminal.format", with: ScriptedFailure())
    let h = Harness(before: script.before)
    h.session.open()
    h.renderer.layout(GridSize(columns: 50, rows: 20))
    #expect(await eventually { await h.data.streams.count == 1 })
    await h.data.last?.push(snapshotAndResize)
    #expect(await eventually { h.session.state == .disconnected(reason: "scripted failure", retrying: false) })
    #expect(h.recorder.entries.contains("data.close"))
    #expect(await h.controls.disconnects == 0)

    h.session.reconnect()  // the retry button
    _ = try #require(await h.goLiveAgain(streams: 2))
    #expect(h.renderer.screens.count == 1)
    #expect(await h.controls.connects == 1)
}

@MainActor
@Test func aStreamThatEndsBeforeTheFirstMessageRetries() async throws {
    let h = Harness()
    h.session.open()
    h.renderer.layout(GridSize(columns: 50, rows: 20))
    #expect(await eventually { await h.data.streams.count == 1 })
    await h.data.last?.end(code: notResumable)  // the server ended it: the control connection is fine
    _ = try #require(await h.goLiveAgain(streams: 2))
    #expect(await h.controls.disconnects == 0)
    #expect(h.renderer.screens.count == 1)
}

@MainActor
@Test func aStreamErrorRetries() async throws {
    let h = Harness()
    let first = try #require(await h.goLive())
    await first.fail(ConnectionClosed(code: 0, reason: nil, underlying: "socket error"))
    _ = try #require(await h.goLiveAgain(streams: 2))
    #expect(await h.controls.disconnects == 0)
}

@MainActor
@Test func aWriteOnADeadControlConnectionReconnects() async throws {
    // The reconnect comes back as a new client (the old one ended): RESUME is not possible.
    let h = Harness(clientID: { $0 == 1 ? "client:me" : "client:other" })
    _ = try #require(await h.goLive())
    let old = try #require(await h.controls.current)
    await old.close()  // the control connection died; the data stream did not notice
    h.renderer.type("x")
    _ = try #require(await h.goLiveAgain(streams: 2))
    #expect(await h.controls.connects == 2)
    #expect(h.recorder.entries.contains("data.drop"))
    #expect(!h.recorder.entries.contains("data.resume"))
    h.recorder.clear()
    h.renderer.type("y")
    #expect(await eventually { h.recorder.entries == [#"write "y""#] })
}

@MainActor
@Test func aResizeOnADeadControlConnectionResumes() async throws {
    let h = Harness()
    let stream = try #require(await h.goLive())
    h.sizeOwner.value = "client:me"  // the continued client still owns the block
    let old = try #require(await h.controls.current)
    await old.close()
    h.renderer.layout(GridSize(columns: 50, rows: 12))
    // The resize fails, the stream is dropped and resumed on a reconnect that continued the client.
    #expect(await eventually(timeout: .seconds(3)) { await stream.resumes == 1 && h.session.state == .live })
    #expect(await h.controls.connects == 2)
    #expect(await h.data.streams.count == 1)
    // The size that failed is sent again on the new connection.
    #expect(await eventually(timeout: .seconds(3)) { !h.session.sizeSyncFailed })
    #expect(h.recorder.entries.filter { $0 == "resize 50x12" }.count == 2)
    #expect(h.renderer.screens.count == 1)
}

// MARK: input and size sync

@MainActor
@Test func inputIsDroppedWhileNotConnected() async throws {
    let h = Harness()
    h.session.open()
    h.renderer.type("early")
    try await Task.sleep(for: .milliseconds(20))
    _ = try #require(await h.goLive())
    h.renderer.type("x")
    #expect(await eventually { h.recorder.entries.contains(#"write "x""#) })
    await h.session.suspend()
    h.renderer.type("late")
    h.session.sendText("late", submit: false)
    try await Task.sleep(for: .milliseconds(50))
    #expect(h.recorder.entries.filter { $0.hasPrefix("write") } == [#"write "x""#])
}

@MainActor
@Test func composeTextDoesNotOvertakeAHeldEscape() async throws {
    let h = Harness()
    _ = try #require(await h.goLive())
    h.recorder.clear()
    h.renderer.type("\u{1B}")  // held for 50 ms in case a sequence follows
    try await Task.sleep(for: .milliseconds(10))
    h.session.sendText("hi", submit: false)
    #expect(await eventually { !h.recorder.entries.isEmpty })
    try await Task.sleep(for: .milliseconds(100))
    #expect(h.recorder.entries == [#"write "\u{1B}hi""#])
}

@MainActor
@Test func sizeSyncFailureClearsAfterAGoodResize() async throws {
    let script = ServerScript()
    script.failNext("session.own_block", with: ScriptedFailure())
    let h = Harness(before: script.before)
    _ = try #require(await h.goLive())
    #expect(h.session.sizeSyncFailed)
    h.renderer.layout(GridSize(columns: 50, rows: 12))
    #expect(await eventually(timeout: .seconds(3)) { !h.session.sizeSyncFailed })
    #expect(h.recorder.entries.contains("resize 50x12"))
}

@MainActor
@Test func composeTextLeavesAHeldReplyHeld() async throws {
    let h = Harness()
    _ = try #require(await h.goLive())
    h.recorder.clear()
    h.renderer.type("\u{1B}]11;rgb:0000/")  // the start of an OSC color reply
    try await Task.sleep(for: .milliseconds(10))
    h.session.sendText("hi", submit: false)
    #expect(await eventually { !h.recorder.entries.isEmpty })
    h.renderer.type("0000/0000\u{1B}\\")  // the rest of the reply: dropped
    try await Task.sleep(for: .milliseconds(100))
    #expect(h.recorder.entries == [#"write "hi""#])
}

@MainActor
@Test func aLateWriteFailureFromTheOldAttemptKeepsNewInput() async throws {
    let script = ServerScript()
    let h = Harness(before: script.before)
    let first = try #require(await h.goLive())
    let writeGate = script.hold("com.superlogical.terminal.write")
    script.failNext("com.superlogical.terminal.write", with: ScriptedFailure())
    h.renderer.type("a")
    #expect(await eventually { h.recorder.entries.contains(#"write "a""#) })
    await first.end(code: notResumable)  // data-only failure: same control connection, retry
    _ = try #require(await h.goLiveAgain(streams: 2))
    h.renderer.type("b")  // queued behind the old write
    try await Task.sleep(for: .milliseconds(20))
    await writeGate.open()  // the old write fails now
    #expect(await eventually { h.recorder.entries.contains(#"write "b""#) })
    #expect(h.session.state == .live)
    #expect(await h.data.streams.count == 2)
}
