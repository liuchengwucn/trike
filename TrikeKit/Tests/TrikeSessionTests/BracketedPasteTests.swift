import Testing
@testable import TrikeSession

private let esc = "\u{1B}"

private func tracker(_ chunks: String...) -> BracketedPasteTracker {
    var tracker = BracketedPasteTracker()
    for chunk in chunks { tracker.feed(Array(chunk.utf8)) }
    return tracker
}

@Test func bracketedPasteOnAndOff() {
    #expect(tracker("\(esc)[?2004h").enabled)
    #expect(!tracker("\(esc)[?2004h", "text \(esc)[?2004l").enabled)
}

@Test func bracketedPasteAmongOtherModes() {
    #expect(tracker("\(esc)[?1049;2004h").enabled)
}

@Test func bracketedPasteSplitAcrossChunks() {
    #expect(tracker("abc\(esc)[?20", "04h").enabled)
    #expect(tracker("abc\(esc)", "[?2004h").enabled)
}

@Test func resetToInitialStateTurnsBracketedPasteOff() {
    #expect(!tracker("\(esc)[?2004h", "\(esc)c").enabled)
}

@Test func unrelatedModesLeaveBracketedPasteAlone() {
    #expect(tracker("\(esc)[?2004h", "\(esc)[?25l\(esc)[2J").enabled)
    #expect(!tracker("\(esc)[?25h").enabled)
}

@Test func escapeCancelsAnUnfinishedSequence() {
    #expect(tracker("\(esc)[?20\(esc)[?2004h").enabled)
    #expect(tracker("\(esc)[?20", "\(esc)[?2004h").enabled)
    #expect(!tracker("\(esc)[?20\u{18}04h").enabled)  // CAN: "04h" is plain text
    #expect(!tracker("\(esc)[?20\u{1A}04h").enabled)  // SUB
}

@Test func encodeWithoutBracketedPaste() {
    #expect(InputEncoder.encode("a\nb", submit: true, bracketed: false) == "a\rb\r")
    #expect(InputEncoder.encode("", submit: false, bracketed: false) == "")
}

@Test func encodeDefaultsToBracketedPaste() {
    #expect(InputEncoder.encode("a", submit: false) == "\(esc)[200~a\(esc)[201~")
}

@MainActor
@Test func composeFollowsTheTerminalsBracketedPasteMode() async throws {
    let h = Harness()
    let stream = try #require(await h.goLive())  // seed "SEED": no bracketed paste
    h.recorder.clear()
    #expect(h.session.sendText("x", submit: false))
    #expect(await eventually { h.recorder.entries == [#"write "x""#] })

    await stream.push(Array("\(esc)[?2004h".utf8))
    #expect(await eventually { await stream.hasProcessed(2) })
    h.recorder.clear()
    #expect(h.session.sendText("x", submit: false))
    #expect(await eventually { h.recorder.entries == [#"write "\u{1B}[200~x\u{1B}[201~""#] })
}

@MainActor
@Test func aSeedWithBracketedPasteOnMakesComposePaste() async throws {
    let h = Harness(seed: "\u{1B}[?2004hSEED")
    _ = try #require(await h.goLive())
    h.recorder.clear()
    #expect(h.session.sendText("x", submit: true))
    #expect(await eventually { h.recorder.entries == [#"write "\u{1B}[200~x\u{1B}[201~\r""#] })
}
