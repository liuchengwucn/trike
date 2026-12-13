import Foundation
import Testing
import TrikeClient
import TrikeProtocol
import TrikeSession

private let macTakesOver = rexMessage(#"{"type":"resize","cols":215,"rows":67,"owner":"client:mac"}"#)

@MainActor
@Test func aResizeNamingAnotherOwnerMarksTheBlockTakenOver() async throws {
    let h = Harness()
    let stream = try #require(await h.goLive())
    #expect(!h.session.takenOver)

    // Our own resize (owner = us) changes nothing.
    await stream.push(rexMessage(#"{"type":"resize","cols":50,"rows":12,"owner":"client:me"}"#))
    #expect(await eventually { await stream.hasProcessed(2) })
    #expect(!h.session.takenOver)

    await stream.push(macTakesOver)
    #expect(await eventually { h.session.takenOver })
    #expect(!h.session.sizeSyncFailed)
    #expect(h.session.state == .live)

    // No owner: still at the Mac's size, still taken over until the user retakes it.
    await stream.push(rexMessage(#"{"type":"resize","cols":215,"rows":67,"owner":null}"#))
    #expect(await eventually { await stream.hasProcessed(4) })
    #expect(h.session.takenOver)
}

@MainActor
@Test func retakeStartsOverWithoutRetryAndKeepsTheMacSize() async throws {
    let h = Harness()
    let first = try #require(await h.goLive())
    await first.push(macTakesOver)
    #expect(await eventually { h.session.takenOver })
    h.recorder.clear()

    h.session.retake()
    #expect(!h.session.takenOver)
    #expect(h.session.state == .connecting)
    _ = try #require(await h.goLiveAgain(streams: 2))
    #expect(h.recorder.entries.contains("data.close"))  // the old stream
    #expect(h.recorder.entries.contains("session.own_block"))
    #expect(h.recorder.entries.contains("resize 50x20"))
    #expect(h.recorder.entries.contains("data.open ticket-2"))
    // The size recorded at the first take is kept: asking again would record the Mac's current
    // size, which is the one it took over at (fine here), but never ours.
    #expect(!h.recorder.entries.contains("com.superlogical.terminal.size"))
    #expect(h.renderer.screens.count == 2)
    #expect(await h.controls.disconnects == 0)

    // Giving it back later still restores the size from before the first take.
    h.recorder.clear()
    await h.session.suspend()
    #expect(h.recorder.entries == ["session.disown_block", "resize 120x40", "data.close"])
}

@MainActor
@Test func retakeDoesNothingUnlessTakenOver() async throws {
    let h = Harness()
    _ = try #require(await h.goLive())
    h.recorder.clear()
    h.session.retake()
    try await Task.sleep(for: .milliseconds(50))
    #expect(h.recorder.entries.isEmpty)
    #expect(await h.data.streams.count == 1)
}

@MainActor
@Test func ownershipComingBackSeedsAgainOnTheSameStream() async throws {
    let h = Harness(holdFormat: false)
    let stream = try #require(await h.goLive())
    await stream.push(macTakesOver)
    #expect(await eventually { h.session.takenOver })
    h.recorder.clear()

    await stream.push(rexMessage(#"{"type":"resize","cols":50,"rows":20,"owner":"client:me"}"#))
    #expect(await eventually { h.renderer.screens.count == 2 })
    #expect(!h.session.takenOver)
    #expect(await eventually { h.session.state == .live })
    #expect(h.recorder.entries == ["com.superlogical.terminal.format"])  // no own, no new stream
    #expect(await h.data.streams.count == 1)
}

@MainActor
@Test func sendTextReportsWhetherItWasQueued() async throws {
    let h = Harness(retryDelay: .seconds(10))
    #expect(!h.session.sendText("early", submit: true))
    let stream = try #require(await h.goLive())
    #expect(h.session.sendText("ls", submit: true))
    #expect(await eventually { h.recorder.entries.contains(#"write "ls\r""#) })

    await stream.end(code: notResumable)  // dropped: nothing to send on while waiting for the retry
    #expect(await eventually { h.session.state == .disconnected(reason: "data connection closed (code 1012)", retrying: true) })
    #expect(!h.session.sendText("lost", submit: false))
    await h.session.close()
}

@MainActor
@Test func aStreamWithoutThemeGetsTheDefaultColors() async throws {
    let h = Harness()
    let first = try #require(await h.goLive())
    #expect(h.renderer.themes == [RexTheme()])  // no `theme` message before the seed
    await first.push(rexMessage(##"{"type":"theme","background":"#000000"}"##))
    #expect(await eventually { h.renderer.themes.count == 2 })

    await first.end(code: notResumable)
    _ = try #require(await h.goLiveAgain(streams: 2))  // the Mac went back to the default colors
    #expect(h.renderer.themes.count == 3)
    #expect(h.renderer.themes.last == RexTheme())

    // A stream that does send a theme keeps it (no default applied over it).
    await h.session.suspend()
    h.session.reconnect()
    #expect(await eventually { await h.data.streams.count == 3 })
    let third = try #require(await h.data.last)
    await third.push(snapshotAndResize + rexMessage(##"{"type":"theme","background":"#101010"}"##))
    #expect(await eventually { h.session.state == .live })
    #expect(h.renderer.themes.last?.background == "#101010")
}

private let macTheme = RexTheme(background: "#011627", palette: [1: "#ef5350"], scheme: "dark")
private let setMacTheme = ##"set_theme {"background":"#011627","palette":["1=#ef5350"],"scheme":"dark"}"##

@MainActor
@Test func aBlockWithoutThemeGetsThePreferredOneWhenTaken() async throws {
    let h = Harness()
    h.session.preferredTheme = macTheme
    let reported = ThemeLog()
    h.session.onTheme = { reported.items.append($0) }
    let stream = try #require(await h.goLive())
    #expect(await eventually { h.recorder.entries.contains(setMacTheme) })
    #expect(h.renderer.themes == [macTheme])  // drawn at once, not the defaults first

    // The server echoes it: applied again (idempotent), reported, and never set twice.
    await stream.push(rexMessage(##"{"type":"theme","background":"#011627","palette":["1=#ef5350"],"scheme":"dark"}"##))
    #expect(await eventually { h.renderer.themes.count == 2 })
    #expect(reported.items == [macTheme])
    await stream.push(rexMessage(#"{"type":"resize","cols":215,"rows":67,"owner":"client:mac"}"#))
    #expect(await eventually { h.session.takenOver })
    await stream.push(rexMessage(#"{"type":"resize","cols":50,"rows":20,"owner":"client:me"}"#))
    #expect(await eventually { h.renderer.screens.count == 2 && h.session.state == .live })
    #expect(h.recorder.entries.filter { $0.hasPrefix("set_theme") }.count == 1)
}

@MainActor
@Test func aBlockWithAThemeIsNeverGivenThePreferredOne() async throws {
    let h = Harness()
    h.session.preferredTheme = macTheme
    let reported = ThemeLog()
    h.session.onTheme = { reported.items.append($0) }
    h.session.open()
    h.renderer.layout(GridSize(columns: 50, rows: 20))
    #expect(await eventually { await h.data.streams.count == 1 })
    let stream = try #require(await h.data.last)
    await stream.push(snapshotAndResize + rexMessage(##"{"type":"theme","background":"#101010"}"##))
    #expect(await eventually { h.session.state == .live })
    #expect(h.renderer.themes == [RexTheme(background: "#101010")])
    #expect(reported.items == [RexTheme(background: "#101010")])
    #expect(!h.recorder.entries.contains { $0.hasPrefix("set_theme") })
}

@MainActor
@Test func thePreferredThemeWaitsUntilTheBlockIsOurs() async throws {
    let h = Harness()
    let first = try #require(await h.goLive())  // no preferred theme yet: the defaults
    #expect(h.renderer.themes == [RexTheme()])
    h.session.preferredTheme = macTheme
    await first.push(macTakesOver)
    #expect(await eventually { h.session.takenOver })

    // The automatic retry while taken over does not take the block: no set_theme.
    await first.end(code: notResumable)
    let second = try #require(await h.goLiveAgain(streams: 2))
    #expect(h.renderer.themes == [RexTheme(), RexTheme()])  // each stream's defaults
    #expect(!h.recorder.entries.contains { $0.hasPrefix("set_theme") })

    // Handed back: ours, still without a theme.
    await second.push(rexMessage(#"{"type":"resize","cols":50,"rows":20,"owner":"client:me"}"#))
    #expect(await eventually { h.recorder.entries.contains(setMacTheme) })
    #expect(h.renderer.themes.last == macTheme)
}

@MainActor
@Test func theAutomaticRetryDoesNotRetakeATakenOverBlock() async throws {
    let h = Harness()
    let first = try #require(await h.goLive())
    await first.push(macTakesOver)
    #expect(await eventually { h.session.takenOver })
    h.recorder.clear()

    await first.end(code: notResumable)  // fails while taken over: the retry must not own or resize
    _ = try #require(await h.goLiveAgain(streams: 2))
    #expect(h.session.takenOver)
    #expect(h.renderer.screens.count == 2)
    #expect(h.recorder.entries.contains("data.open ticket-2"))
    #expect(!h.recorder.entries.contains("session.own_block"))
    #expect(!h.recorder.entries.contains { $0.hasPrefix("resize") })

    // Grid changes are not sent while taken over.
    h.renderer.layout(GridSize(columns: 50, rows: 12))
    try await Task.sleep(for: .milliseconds(400))  // past the 200 ms debounce
    #expect(!h.recorder.entries.contains { $0.hasPrefix("resize") })

    // The banner's button takes it back.
    h.session.retake()
    _ = try #require(await h.goLiveAgain(streams: 3))
    #expect(!h.session.takenOver)
    #expect(h.recorder.entries.contains("session.own_block"))
    #expect(h.recorder.entries.contains("resize 50x12"))
}

@MainActor
@Test func reconnectAfterFailuresWhileTakenOverTakesTheBlock() async throws {
    let h = Harness(retryDelays: [])  // no automatic retry: it stops at the first failure
    let first = try #require(await h.goLive())
    await first.push(macTakesOver)
    #expect(await eventually { h.session.takenOver })
    await first.end(code: notResumable)
    #expect(await eventually { if case .disconnected(_, false) = h.session.state { true } else { false } })
    #expect(h.session.takenOver)
    h.recorder.clear()

    h.session.reconnect()  // the retry button: a user action
    #expect(!h.session.takenOver)
    _ = try #require(await h.goLiveAgain(streams: 2))
    #expect(h.recorder.entries.contains("session.own_block"))
    #expect(h.recorder.entries.contains("resize 50x20"))
    #expect(!h.session.takenOver)
}

@MainActor
@Test func ownershipComingBackSendsAGridChangedWhileTakenOver() async throws {
    let h = Harness()
    let stream = try #require(await h.goLive())
    await stream.push(macTakesOver)
    #expect(await eventually { h.session.takenOver })
    h.renderer.layout(GridSize(columns: 50, rows: 12))
    try await Task.sleep(for: .milliseconds(20))
    h.recorder.clear()
    await stream.push(rexMessage(#"{"type":"resize","cols":50,"rows":20,"owner":"client:me"}"#))
    #expect(await eventually(timeout: .seconds(3)) { h.recorder.entries.contains("resize 50x12") })
    #expect(!h.recorder.entries.contains("session.own_block"))
}

@MainActor
@Test func theClientIDComesWithItsConnection() async throws {
    let h = Harness(clientID: { "client:conn\($0)" })
    _ = try #require(await h.goLive())
    let old = try #require(await h.controls.current)
    await old.close()  // the next attempt gets connection 2, with another client ID
    h.renderer.type("x")
    let stream = try #require(await h.goLiveAgain(streams: 2))
    #expect(await h.controls.connects == 2)

    await stream.push(rexMessage(#"{"type":"resize","cols":50,"rows":20,"owner":"client:conn2"}"#))
    #expect(await eventually { await stream.hasProcessed(2) })
    #expect(!h.session.takenOver)  // our own (new) ID
    await stream.push(rexMessage(#"{"type":"resize","cols":50,"rows":20,"owner":"client:conn1"}"#))
    #expect(await eventually { h.session.takenOver })  // the old connection's ID is someone else now
}

@MainActor
@Test func aHandBackDuringTheFirstSeedDoesNotRunTwoSeedsAtOnce() async throws {
    let h = Harness(holdFormat: true)
    h.session.open()
    h.renderer.layout(GridSize(columns: 50, rows: 20))
    #expect(await eventually { await h.data.streams.count == 1 })
    let stream = try #require(await h.data.last)
    await stream.push(snapshotAndResize)
    #expect(await eventually { h.recorder.entries.contains("com.superlogical.terminal.format") })
    await stream.push(macTakesOver)
    await stream.push(rexMessage(#"{"type":"resize","cols":50,"rows":20,"owner":"client:me"}"#))
    #expect(await eventually { await stream.hasProcessed(3) })
    #expect(h.recorder.entries.filter { $0 == "com.superlogical.terminal.format" }.count == 1)

    await h.gate.open()  // the first answer may predate the hand-back: one more seed, then live
    #expect(await eventually { h.session.state == .live })
    #expect(h.recorder.entries.filter { $0 == "com.superlogical.terminal.format" }.count == 2)
    #expect(h.renderer.screens.count == 1)
}

// MARK: a foreign owner is verified before it counts as a take-over

@MainActor
@Test func aForeignOwnerOnALiveControlConnectionIsATakeOver() async throws {
    let h = Harness()
    let stream = try #require(await h.goLive())
    h.recorder.clear()
    await stream.push(macTakesOver)
    #expect(await eventually { h.session.takenOver })
    #expect(h.recorder.entries == ["com.superlogical.terminal.size"])  // the check, on the same connection
    #expect(h.session.state == .live)
    #expect(await h.data.streams.count == 1)
}

@MainActor
@Test func aForeignOwnerAfterOurControlConnectionDiedIsAConnectionLoss() async throws {
    // The server dropped our control connection and handed the block back to the Mac; the data
    // stream still delivered the resize that says so.
    let h = Harness()
    let stream = try #require(await h.goLive())
    let first = try #require(await h.controls.current)
    await first.close()
    h.recorder.clear()
    await stream.push(macTakesOver)
    // The stream is dropped and resumed on a reconnect that continued the client; the block is
    // still the Mac's, so it is taken again and seeded again.
    #expect(await eventually { await stream.resumes == 1 && h.renderer.screens.count == 2 && h.session.state == .live })
    #expect(h.recorder.entries.contains("data.drop"))
    #expect(h.recorder.entries.contains("session.own_block"))
    #expect(!h.session.takenOver)
    #expect(await h.controls.connects == 2)
    #expect(await h.data.streams.count == 1)
}

@MainActor
@Test func aForeignOwnerAfterOurClientEndedStartsOver() async throws {
    let h = Harness(clientID: { $0 == 1 ? "client:me" : "client:other" })
    let stream = try #require(await h.goLive())
    await h.controls.current?.close()
    h.recorder.clear()
    await stream.push(macTakesOver)
    _ = try #require(await h.goLiveAgain(streams: 2))
    #expect(!h.session.takenOver)
    #expect(h.recorder.entries.contains("session.own_block"))  // the full reopen took the block again
    #expect(!h.recorder.entries.contains("data.resume"))
    #expect(await h.controls.connects == 2)
}

@MainActor
@Test func aForeignOwnerWhoseCheckFailsIsAConnectionLoss() async throws {
    let script = ServerScript()
    let h = Harness(before: script.before)
    let stream = try #require(await h.goLive())
    script.failNext("com.superlogical.terminal.size", with: ConnectionClosed(code: 0, reason: nil, underlying: "gone"))
    h.recorder.clear()
    await stream.push(macTakesOver)
    // The connection still answers as this client: resumed on it.
    #expect(await eventually { await stream.resumes == 1 && h.session.state == .live })
    #expect(!h.session.takenOver)
    #expect(await h.data.streams.count == 1)
}

@MainActor
@Test func aTakeOverCheckFromAnEarlierAttemptIsIgnored() async throws {
    let script = ServerScript()
    let h = Harness(before: script.before)
    let first = try #require(await h.goLive())
    let sizeGate = script.hold("com.superlogical.terminal.size")
    await first.push(macTakesOver)
    #expect(await eventually { h.recorder.entries.last == "com.superlogical.terminal.size" })

    // The stream ends (not the control connection) while the check waits; the retry goes live.
    await first.end(code: notResumable)
    _ = try #require(await h.goLiveAgain(streams: 2))
    await sizeGate.open()  // the old check now says "client:mac"
    try await Task.sleep(for: .milliseconds(50))
    #expect(!h.session.takenOver)
    #expect(h.session.state == .live)
    #expect(await h.data.streams.count == 2)  // and it did not end the new attempt either
}

@MainActor
@Test func aHandBackWhileTheCheckRunsSeedsAgainAndDropsTheCheck() async throws {
    let script = ServerScript()
    let h = Harness(before: script.before)
    let stream = try #require(await h.goLive())
    let sizeGate = script.hold("com.superlogical.terminal.size")
    await stream.push(macTakesOver)
    #expect(await eventually { h.recorder.entries.last == "com.superlogical.terminal.size" })
    await stream.push(rexMessage(#"{"type":"resize","cols":50,"rows":20,"owner":"client:me"}"#))
    #expect(await eventually { h.renderer.screens.count == 2 })
    await sizeGate.open()
    try await Task.sleep(for: .milliseconds(50))
    #expect(!h.session.takenOver)
    #expect(h.session.state == .live)
}

@MainActor
@Test func aSlowCheckOnALiveConnectionEndsInTheBannerNotARetake() async throws {
    let script = ServerScript()
    let h = Harness(before: script.before)
    let stream = try #require(await h.goLive())
    let sizeGate = script.hold("com.superlogical.terminal.size")
    h.recorder.clear()
    await stream.push(macTakesOver)
    try await Task.sleep(for: .milliseconds(300))  // the answer is slow: no verdict yet, and no retry
    #expect(!h.session.takenOver)
    #expect(h.session.state == .live)
    await sizeGate.open()
    #expect(await eventually { h.session.takenOver })
    #expect(!h.recorder.entries.contains("session.own_block"))
    #expect(await h.data.streams.count == 1)
}

@MainActor
@Test func aCheckThatFindsTheBlockOursAgainSeedsAgain() async throws {
    // The Mac took the block and handed it back; the control answer comes before the stream's resize.
    let h = Harness()
    let stream = try #require(await h.goLive())
    h.sizeOwner.value = "client:me"
    await stream.push(macTakesOver)
    #expect(await eventually { h.renderer.screens.count == 2 })
    #expect(await eventually { h.session.state == .live })
    #expect(!h.session.takenOver)
    // The stream's own hand-back resize then changes nothing more.
    await stream.push(rexMessage(#"{"type":"resize","cols":50,"rows":20,"owner":"client:me"}"#))
    #expect(await eventually { await stream.hasProcessed(3) })
    try await Task.sleep(for: .milliseconds(50))
    #expect(h.renderer.screens.count == 2)
    #expect(await h.data.streams.count == 1)
}

@MainActor
@Test func aCheckThatFindsNoOwnerIsATakeOver() async throws {
    let h = Harness()
    let stream = try #require(await h.goLive())
    h.sizeOwner.value = nil
    await stream.push(macTakesOver)
    #expect(await eventually { h.session.takenOver })
    #expect(await h.data.streams.count == 1)
}

@MainActor
@Test func aCheckTheServerRejectsIsATakeOver() async throws {
    // The server answered (with an error): the connection is alive, so no retry takes the block.
    let script = ServerScript()
    let h = Harness(before: script.before)
    let stream = try #require(await h.goLive())
    script.failNext("com.superlogical.terminal.size", with: ScriptedFailure())
    await stream.push(macTakesOver)
    #expect(await eventually { h.session.takenOver })
    #expect(await h.data.streams.count == 1)
}
