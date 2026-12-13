import Foundation
import Testing
import TrikeClient
import TrikeProtocol
@testable import TrikeSession

@MainActor
@Test func resumeAfterNetworkDrop() async throws {
    let h = Harness()
    let stream = try #require(await h.goLive())
    await stream.end(code: 0)
    #expect(await eventually { await stream.resumes == 1 && h.session.state == .live })
    #expect(h.recorder.entries.contains("data.resume"))
    #expect(await h.data.streams.count == 1)  // no new stream
    #expect(h.renderer.screens.count == 1)  // no new seed
    #expect(h.recorder.entries.filter { $0 == "data.connect" }.count == 1)  // no new ticket
    #expect(await h.controls.disconnects == 0)

    await stream.push(Array("after".utf8))
    #expect(await eventually { h.renderer.fed == Array("after".utf8) })
}

@MainActor
@Test func resumeRejectedFallsBackAtOnce() async throws {
    let h = Harness(retryDelays: [.seconds(60)])  // any backoff wait would hang the test
    let stream = try #require(await h.goLive())
    await stream.failNextResume(with: DataRejected(code: 0x03))  // during RESUME: not "block closed"
    await stream.end(code: 0)
    _ = try #require(await h.goLiveAgain(streams: 2))
    #expect(h.session.state == .live)
    #expect(h.renderer.screens.count == 2)
    #expect(await stream.resumes == 1)
}

@MainActor
@Test func newClientMeansFullReopen() async throws {
    let h = Harness(clientID: { $0 == 1 ? "client:me" : "client:other" })
    let stream = try #require(await h.goLive())
    await h.controls.current?.close()
    await stream.end(code: 0)
    _ = try #require(await h.goLiveAgain(streams: 2))
    #expect(!h.recorder.entries.contains("data.resume"))
    #expect(h.renderer.screens.count == 2)
}

@MainActor
@Test func controlLossDropsInsteadOfClosing() async throws {
    let script = ServerScript()
    let h = Harness(before: script.before)
    let stream = try #require(await h.goLive())
    h.recorder.clear()
    // A write that times out on a connection still open: it may have gone through, so it is not
    // sent again, and the stream is dropped (not closed) and resumed.
    script.failNext("com.superlogical.terminal.write", with: RequestTimedOut(method: "com.superlogical.terminal.write"))
    h.renderer.type("x")
    #expect(await eventually { await stream.resumes == 1 && h.session.state == .live })
    #expect(h.recorder.entries.contains("data.drop"))
    #expect(!h.recorder.entries.contains("data.close"))
    #expect(await h.data.streams.count == 1)
    #expect(h.renderer.screens.count == 1)

    h.renderer.type("y")
    #expect(await eventually { h.recorder.entries.contains(#"write "y""#) })
    #expect(h.recorder.entries.filter { $0 == #"write "x""# }.count == 1)
}

// MARK: input on a control connection that a reconnect continued

@MainActor
@Test func inputAfterTheControlConnectionWasContinuedGoesOutOnTheNewOne() async throws {
    let h = Harness()
    let stream = try #require(await h.goLive())
    h.sizeOwner.value = "client:me"  // the continued client still owns the block
    let old = try #require(await h.controls.current)
    await old.close()  // the live directory's token reconnect will continue the client
    h.recorder.clear()
    h.renderer.type("x")
    #expect(await eventually { h.recorder.entries.contains(#"write "x""#) })
    // Not tried on the closed connection first, and not lost: sent once, on the new connection.
    #expect(h.recorder.entries.filter { $0 == #"write "x""# }.count == 1)
    #expect(await h.controls.connects == 2)
    #expect(await eventually(timeout: .seconds(3)) { h.recorder.entries.contains("resize 50x20") })
    #expect(h.recorder.entries.contains("com.superlogical.terminal.size"))  // who owns it now
    #expect(!h.recorder.entries.contains("session.own_block"))
    #expect(!h.recorder.entries.contains("data.drop"))
    #expect(await stream.resumes == 0)
    #expect(h.session.state == .live)
    #expect(h.renderer.screens.count == 1)

    h.recorder.clear()
    h.renderer.type("y")
    #expect(await eventually { h.recorder.entries == [#"write "y""#] })
}

@MainActor
@Test func aContinuedClientThatLostTheBlockTakesItAgainForInput() async throws {
    let h = Harness()  // `terminal.size` names client:mac: the server handed it over meanwhile
    let stream = try #require(await h.goLive())
    await h.controls.current?.close()
    h.recorder.clear()
    h.renderer.type("x")
    #expect(await eventually { h.renderer.screens.count == 2 && h.session.state == .live })
    #expect(h.recorder.entries.contains(#"write "x""#))
    #expect(h.recorder.entries.contains("session.own_block"))
    #expect(await stream.resumes == 0)
    #expect(await h.data.streams.count == 1)
    #expect(!h.session.takenOver)
}

@MainActor
@Test func aWriteCutOffByTheConnectionIsNotSentAgainButWhatWasQueuedIs() async throws {
    let script = ServerScript()
    let h = Harness(before: script.before)
    let stream = try #require(await h.goLive())
    h.sizeOwner.value = "client:me"
    h.recorder.clear()
    let writeGate = script.hold("com.superlogical.terminal.write")
    h.renderer.type("x")
    #expect(await eventually { h.recorder.entries.contains(#"write "x""#) })
    #expect(h.session.sendText("y", submit: false))  // queued behind "x"
    await h.controls.current?.close()  // "x" fails with the connection: it may have arrived
    #expect(await eventually { h.recorder.entries.contains(#"write "y""#) })
    await writeGate.open()
    #expect(await eventually { h.session.state == .live })
    #expect(h.recorder.entries.filter { $0 == #"write "x""# }.count == 1)
    #expect(h.recorder.entries.filter { $0 == #"write "y""# }.count == 1)
    #expect(await h.controls.connects == 2)
    #expect(!h.recorder.entries.contains("data.drop"))
    #expect(await stream.resumes == 0)
}

// MARK: RESUME retries while offline

@MainActor
@Test func resumeIsRetriedWhileOffline() async throws {
    let h = Harness(retryDelays: [.seconds(60)], resumeDelays: [.milliseconds(20)])
    let stream = try #require(await h.goLive())
    h.sizeOwner.value = "client:me"
    await h.controls.current?.close()  // the keepalive noticed while still offline
    await h.controls.failNextConnects(2)  // the control connection does not come back at once
    await stream.failNextResume(with: URLError(.notConnectedToInternet))  // nor the data connection
    await stream.end(code: 1001)
    #expect(await eventually { await stream.resumes == 2 && h.session.state == .live })
    #expect(!h.session.resuming)
    #expect(await h.data.streams.count == 1)  // no full reopen
    #expect(h.renderer.screens.count == 1)
    #expect(await h.controls.connects == 2)
}

@MainActor
@Test func networkChangedEndsTheWaitBetweenResumeTries() async throws {
    let h = Harness(retryDelays: [.seconds(60)], resumeDelays: [.seconds(60)], resumeWindow: .seconds(120))
    let stream = try #require(await h.goLive())
    await stream.failNextResume(with: URLError(.networkConnectionLost))
    await stream.end(code: 0)
    #expect(await eventually { await stream.resumes == 1 })
    #expect(h.session.resuming)
    #expect(await eventually { if case .disconnected(_, retrying: true) = h.session.state { true } else { false } })
    h.session.networkChanged()
    #expect(await eventually { await stream.resumes == 2 && h.session.state == .live })
    #expect(!h.session.resuming)
    #expect(await h.data.streams.count == 1)
}

@MainActor
@Test func resumeGivesUpAfterItsWindowAndReopens() async throws {
    let h = Harness(retryDelays: [.seconds(60)], resumeDelays: [.milliseconds(20)], resumeWindow: .milliseconds(150))
    let stream = try #require(await h.goLive())
    for _ in 0..<100 { await stream.failNextResume(with: URLError(.notConnectedToInternet)) }
    await stream.end(code: 0)
    _ = try #require(await h.goLiveAgain(streams: 2))  // the full reopen, at once
    #expect(await stream.resumes > 1)
    #expect(h.renderer.screens.count == 2)
    #expect(!h.session.resuming)
}

@MainActor
@Test func closeDuringTheWaitBetweenResumeTriesEndsIt() async throws {
    let h = Harness(retryDelays: [.seconds(60)], resumeDelays: [.seconds(60)], resumeWindow: .seconds(120))
    let stream = try #require(await h.goLive())
    await stream.failNextResume(with: URLError(.notConnectedToInternet))
    await stream.end(code: 0)
    #expect(await eventually { await stream.resumes == 1 && h.session.resuming })
    await h.session.close()
    #expect(h.session.state == .suspended)
    #expect(!h.session.resuming)
    try await Task.sleep(for: .milliseconds(50))
    #expect(await stream.resumes == 1)
    #expect(await h.data.streams.count == 1)
}

@Test func resumeRetryableErrors() {
    #expect(BlockSession.resumeRetryable(URLError(.notConnectedToInternet)))
    #expect(BlockSession.resumeRetryable(ConnectionClosed(code: 0, reason: nil, underlying: "gone")))
    #expect(BlockSession.resumeRetryable(RequestTimedOut(method: "data handshake")))
    #expect(!BlockSession.resumeRetryable(DataRejected(code: 0x06)))
    #expect(!BlockSession.resumeRetryable(DataRejected(code: 0x03)))
    #expect(!BlockSession.resumeRetryable(ScriptedFailure()))
}

@MainActor
@Test func blockClosedStillFinal() async throws {
    let h = Harness()
    let stream = try #require(await h.goLive())
    await stream.end(code: 4000)
    #expect(await eventually { h.session.state == .blockClosed })
    try await Task.sleep(for: .milliseconds(50))
    #expect(!h.recorder.entries.contains("data.resume"))
    #expect(await h.data.streams.count == 1)
}

@MainActor
@Test func aSeedLostWithTheControlConnectionIsAskedAgainAfterResume() async throws {
    let h = Harness(holdFormat: true)
    h.session.open()
    h.renderer.layout(GridSize(columns: 50, rows: 20))
    #expect(await eventually { await h.data.streams.count == 1 })
    let stream = try #require(await h.data.last)
    await stream.push(snapshotAndResize)
    #expect(await eventually { h.recorder.entries.contains("com.superlogical.terminal.format") })
    await h.controls.current?.close()  // the format in flight fails with it
    #expect(await eventually { await stream.resumes == 1 })
    #expect(await eventually { h.recorder.entries.filter { $0 == "com.superlogical.terminal.format" }.count == 2 })
    #expect(h.session.state == .seeding)
    await h.gate.open()
    #expect(await eventually { h.session.state == .live })
    #expect(h.renderer.screens.count == 1)
    #expect(await h.data.streams.count == 1)
}

@MainActor
@Test func aDropBeforeTheFirstMessageResumesAndSeedsOnce() async throws {
    let h = Harness()
    h.session.open()
    h.renderer.layout(GridSize(columns: 50, rows: 20))
    #expect(await eventually { await h.data.streams.count == 1 })
    let stream = try #require(await h.data.last)
    await stream.end(code: 1006)
    #expect(await eventually { await stream.resumes == 1 && h.session.state == .seeding })
    await stream.push(snapshotAndResize)
    #expect(await eventually { h.session.state == .live })
    #expect(h.renderer.screens.count == 1)
    #expect(h.session.hasSeeded)
}

@Test func resumableReasons() {
    for code in [0, 1001, 1006, 1011] { #expect(BlockSession.resumable(DataStreamEnded(code: code)), "\(code)") }
    for code in [1000, 1012, 4000] { #expect(!BlockSession.resumable(DataStreamEnded(code: code)), "\(code)") }
    #expect(BlockSession.resumable(ControlConnectionLost(underlying: ScriptedFailure())))
    #expect(!BlockSession.resumable(ScriptedFailure()))
    #expect(BlockSession.classify(RecoveryFailed(underlying: DataStreamEnded(code: 0))) == .connection)
}

// MARK: a reconnected (continued) client: who owns the block now

@MainActor
@Test func resumeOnAReconnectWhereTheMacGotTheBlockTakesItAgain() async throws {
    let h = Harness()  // `terminal.size` names client:mac: the server handed it over meanwhile
    let stream = try #require(await h.goLive())
    await h.controls.current?.close()
    h.recorder.clear()
    await stream.end(code: 0)
    #expect(await eventually { h.renderer.screens.count == 2 && h.session.state == .live })
    let entries = h.recorder.entries
    let resume = try #require(entries.firstIndex(of: "data.resume"))
    let check = try #require(entries.firstIndex(of: "com.superlogical.terminal.size"))
    let own = try #require(entries.firstIndex(of: "session.own_block"))
    #expect(resume < check && check < own)
    #expect(entries.contains("resize 50x20"))
    #expect(await h.data.streams.count == 1)
    #expect(await h.controls.connects == 2)
    #expect(!h.session.takenOver)
}

@MainActor
@Test func resumeOnAReconnectThatKeptTheBlockSendsTheGridAgain() async throws {
    let h = Harness()
    let stream = try #require(await h.goLive())
    h.sizeOwner.value = "client:me"
    await h.controls.current?.close()
    h.recorder.clear()
    await stream.end(code: 0)
    #expect(await eventually { await stream.resumes == 1 && h.session.state == .live })
    // The same grid as before, sent anyway: someone may have resized the block meanwhile.
    #expect(await eventually(timeout: .seconds(3)) { h.recorder.entries.contains("resize 50x20") })
    #expect(!h.recorder.entries.contains("session.own_block"))
    #expect(h.renderer.screens.count == 1)
}

@MainActor
@Test func resumeOnTheSameConnectionAsksNoOwner() async throws {
    let h = Harness()
    let stream = try #require(await h.goLive())
    h.recorder.clear()
    await stream.end(code: 1006)
    #expect(await eventually { await stream.resumes == 1 && h.session.state == .live })
    try await Task.sleep(for: .milliseconds(300))
    #expect(h.recorder.entries == ["data.resume"])
}

@MainActor
@Test func anOwnerCheckLostWithTheConnectionMeansFullReopen() async throws {
    let script = ServerScript()
    let h = Harness(before: script.before)
    let stream = try #require(await h.goLive())
    await h.controls.current?.close()
    script.failNext("com.superlogical.terminal.size", with: ConnectionClosed(code: 0, reason: nil, underlying: "gone"))
    await stream.end(code: 0)
    _ = try #require(await h.goLiveAgain(streams: 2))
    #expect(await stream.resumes == 1)
    #expect(h.renderer.screens.count == 2)
}

// MARK: late failures from the connection before the RESUME

@MainActor
@Test func aLateWriteFailureFromTheOldConnectionKeepsTheResumedStream() async throws {
    let script = ServerScript()
    let h = Harness(before: script.before)
    let stream = try #require(await h.goLive())
    h.sizeOwner.value = "client:me"
    script.failNext("com.superlogical.terminal.write", with: ConnectionClosed(code: 0, reason: nil, underlying: "late"))
    let writeGate = script.hold("com.superlogical.terminal.write")
    h.renderer.type("x")
    #expect(await eventually { h.recorder.entries.contains(#"write "x""#) })
    await h.controls.abandonCurrent()  // reconnected; the old socket still answers late
    await stream.end(code: 0)
    #expect(await eventually { await stream.resumes == 1 && h.session.state == .live })
    #expect(await h.controls.connects == 2)
    h.renderer.type("y")  // queued behind the old write
    try await Task.sleep(for: .milliseconds(20))
    await writeGate.open()  // the old write fails now
    #expect(await eventually { h.recorder.entries.contains(#"write "y""#) })
    try await Task.sleep(for: .milliseconds(50))
    #expect(!h.recorder.entries.contains("data.drop"))
    #expect(await stream.resumes == 1)
    #expect(h.session.state == .live)
}

@MainActor
@Test func aLateSeedFailureFromTheOldConnectionKeepsTheResumedStream() async throws {
    let script = ServerScript()
    let h = Harness(before: script.before)
    script.failNext("com.superlogical.terminal.format", with: ConnectionClosed(code: 0, reason: nil, underlying: "late"))
    let formatGate = script.hold("com.superlogical.terminal.format")
    h.session.open()
    h.renderer.layout(GridSize(columns: 50, rows: 20))
    #expect(await eventually { await h.data.streams.count == 1 })
    let stream = try #require(await h.data.last)
    await stream.push(snapshotAndResize)
    #expect(await eventually { h.recorder.entries.contains("com.superlogical.terminal.format") })
    h.sizeOwner.value = "client:me"
    await h.controls.abandonCurrent()
    await stream.end(code: 0)
    #expect(await eventually { await stream.resumes == 1 })
    await formatGate.open()  // the old seed fails late; the new connection's seed goes through
    #expect(await eventually { h.session.state == .live && h.renderer.screens.count == 1 })
    try await Task.sleep(for: .milliseconds(50))
    #expect(!h.recorder.entries.contains("data.drop"))
    #expect(await stream.resumes == 1)
}

// MARK: backoff

@MainActor
@Test func repeatedResumeFailuresBackOff() async throws {
    let h = Harness(retryDelays: [.seconds(60)], stableAfter: .seconds(60))
    let first = try #require(await h.goLive())
    await first.failNextResume(with: DataRejected(code: 0x06))
    await first.end(code: 0)
    let second = try #require(await h.goLiveAgain(streams: 2))  // the first one: at once
    await second.failNextResume(with: DataRejected(code: 0x06))
    await second.end(code: 0)
    #expect(await eventually { if case .disconnected(_, retrying: true) = h.session.state { true } else { false } })
    try await Task.sleep(for: .milliseconds(150))
    #expect(await h.data.streams.count == 2)  // the second in a row waits out the backoff
    await h.session.close()
}
