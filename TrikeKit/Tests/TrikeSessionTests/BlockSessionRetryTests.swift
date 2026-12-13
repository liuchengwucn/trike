import Foundation
import Testing
import TrikeProtocol

@testable import TrikeClient
@testable import TrikeSession

private func rex(_ code: String) -> RexError {
    RexError(method: "m", error: ["code": .string(code), "message": "x"])
}

@Test func failuresAreClassified() {
    let connection: [any Error] = [
        ConnectionClosed(code: 0, reason: nil, underlying: "x"), RequestTimedOut(method: "m"),
        DataStreamEnded(code: 1006), URLError(.notConnectedToInternet), DataRejected(code: 0x02),
        DataRejected(code: 0x04), DataRejected(code: 0x06),
        NSError(domain: NSPOSIXErrorDomain, code: Int(ECONNREFUSED)), CancellationError(),
    ]
    for error in connection { #expect(BlockSession.classify(error) == .connection, "\(error)") }
    let gone: [any Error] = [rex("not_found"), rex("session_not_found"), DataRejected(code: 0x03)]
    for error in gone { #expect(BlockSession.classify(error) == .blockGone, "\(error)") }
    let permanent: [any Error] = [
        rex("method_not_found"), rex("bad_request"), rex("conflict"), ProtocolViolation("x"),
        DataRejected(code: 0x05), DataRejected(code: 0x07), ScriptedFailure(),
    ]
    for error in permanent { #expect(BlockSession.classify(error) == .permanent, "\(error)") }
}

@MainActor
@Test func aSessionThatNoLongerExistsClosesTheBlock() async throws {
    let script = ServerScript()
    script.failNext("session.attach", with: rex("session_not_found"))
    let h = Harness(before: script.before)
    h.session.open()
    h.renderer.layout(GridSize(columns: 50, rows: 20))
    #expect(await eventually { h.session.state == .blockClosed })
    try await Task.sleep(for: .milliseconds(50))
    #expect(await h.data.streams.isEmpty)  // and no retry
}

@MainActor
@Test func aBlockThatNoLongerExistsClosesTheBlock() async throws {
    let script = ServerScript()
    script.failNext("data.connect", with: rex("not_found"))
    let h = Harness(before: script.before)
    h.session.open()
    h.renderer.layout(GridSize(columns: 50, rows: 20))
    #expect(await eventually { h.session.state == .blockClosed })
}

@MainActor
@Test func aRefusedStreamStopsUntilReconnect() async throws {
    let h = Harness(rejectFirst: 0x05)  // REJECT "handshake malformed": the same again next time
    h.session.open()
    h.renderer.layout(GridSize(columns: 50, rows: 20))
    #expect(await eventually {
        if case .disconnected(_, retrying: false) = h.session.state { true } else { false }
    })
    #expect(await h.data.streams.isEmpty)
    h.session.reconnect()
    _ = try #require(await h.goLiveAgain(streams: 1))
}

@MainActor
@Test func aProtocolErrorOnTheStreamStopsUntilReconnect() async throws {
    let h = Harness()
    let first = try #require(await h.goLive())
    await first.fail(ProtocolViolation("text message on a data connection"))
    #expect(await eventually {
        if case .disconnected(_, retrying: false) = h.session.state { true } else { false }
    })
    try await Task.sleep(for: .milliseconds(50))
    #expect(await h.data.streams.count == 1)
}

@MainActor
@Test func theBackoffStartsOverOnlyAfterStayingLive() async throws {
    let h = Harness(retryDelays: [.zero, .seconds(10)], stableAfter: .milliseconds(300))
    _ = try #require(await h.goLive())
    try await Task.sleep(for: .milliseconds(400))
    await h.data.last?.end(code: notResumable)
    _ = try #require(await h.goLiveAgain(streams: 2))  // retried at once (step 0)
    await h.data.last?.end(code: notResumable)  // dropped again right after its seed: not reset
    #expect(await eventually {
        if case .disconnected(_, retrying: true) = h.session.state { true } else { false }
    })
    try await Task.sleep(for: .milliseconds(150))
    #expect(await h.data.streams.count == 2)  // waiting out the 10 s step

    h.session.networkChanged()  // resets the backoff
    _ = try #require(await h.goLiveAgain(streams: 3))
    try await Task.sleep(for: .milliseconds(400))  // live long enough: starts over
    await h.data.last?.end(code: notResumable)
    _ = try #require(await h.goLiveAgain(streams: 4))
    await h.data.last?.end(code: notResumable)  // the second failure in a row waits again
    try await Task.sleep(for: .milliseconds(150))
    #expect(await h.data.streams.count == 4)
}

@MainActor
@Test func networkChangedDuringTheTeardownWaitsForIt() async throws {
    // `failed()` is still closing the stream (and will drop the closed control connection) when
    // the network comes back; the new attempt must wait for the teardown.
    let h = Harness(retryDelays: [.seconds(10)])
    let first = try #require(await h.goLive())
    let closeGate = await first.holdClose()
    await h.controls.current?.close()
    await first.end(code: notResumable)
    #expect(await eventually {
        if case .disconnected(_, retrying: true) = h.session.state { true } else { false }
    })
    h.session.networkChanged()
    try await Task.sleep(for: .milliseconds(50))
    #expect(await h.data.streams.count == 1)
    #expect(await h.controls.connects == 1)

    await closeGate.open()
    _ = try #require(await h.goLiveAgain(streams: 2))  // at once, not after 10 s
    #expect(await h.controls.connects == 2)  // on a new control connection
    try await Task.sleep(for: .milliseconds(100))
    #expect(h.session.state == .live)
    #expect(await h.data.streams.count == 2)
}
