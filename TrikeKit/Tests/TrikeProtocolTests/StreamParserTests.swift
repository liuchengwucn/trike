import Foundation
import Testing
import TrikeProtocol

private let nonce: UInt64 = 1_234_567_890_123
private let marker = Array("\u{1B}_rex1;\(nonce);".utf8)
private let st: [UInt8] = [0x1B, 0x5C]

private func rex(_ json: String) -> [UInt8] { marker + Array(json.utf8) + st }
private func rex(_ json: String, nonce: UInt64) -> [UInt8] { Array("\u{1B}_rex1;\(nonce);\(json)".utf8) + st }
private func json(_ text: String) -> JSONValue { try! JSONValue.parse(Data(text.utf8)) }

private let snap = Array("GHOSTSNP".utf8) + (0...255).map { UInt8($0) }
private let resizeJSON = #"{"type":"resize","cols":80,"rows":24,"cell_width_px":0,"cell_height_px":0,"owner":null}"#
private let exitedJSON = #"{"type":"child_exited","exit_code":3}"#
private let parts: [[UInt8]] = [snap, rex(resizeJSON), Array("hello\r\n".utf8), rex(exitedJSON), Array("bye".utf8)]
private let stream = parts.flatMap { $0 }

private func expected() -> [SummaryItem] {
    var o = [0]
    for p in parts { o.append(o.last! + p.count) }
    return [
        SummaryItem(type: "snapshot", offset: o[0], length: parts[0].count),
        SummaryItem(type: "message", offset: o[1], payload: json(resizeJSON)),
        SummaryItem(type: "vt", offset: o[2], length: parts[2].count),
        SummaryItem(type: "message", offset: o[3], payload: json(exitedJSON)),
        SummaryItem(type: "vt", offset: o[4], length: parts[4].count),
    ]
}

@Test func wholeStream() throws {
    var p = TerminalStreamParser(nonce: nonce)
    #expect(summarize(try p.feed(stream)) == expected())
    #expect(p.buffered == 0)
}

@Test func everySplitPointGivesSameResult() throws {
    for i in 0...stream.count {
        var p = TerminalStreamParser(nonce: nonce)
        let events = try p.feed(stream[..<i]) + p.feed(stream[i...])
        #expect(summarize(events) == expected(), "split at \(i)")
        #expect(p.buffered == 0)
    }
}

@Test func bytewiseFeed() throws {
    let (events, buffered) = try parseChunks(nonce: nonce, data: stream, sizes: Array(repeating: 1, count: stream.count))
    #expect(summarize(events) == expected())
    #expect(buffered == 0)
}

@Test func everythingBeforeFirstMessageIsSnapshot() throws {
    var p = TerminalStreamParser(nonce: nonce)
    #expect(try p.feed(snap) == [.snapshot(offset: 0, bytes: snap)])
    #expect(p.inSnapshot)
}

@Test func foreignNoncePassesThroughAsVt() throws {
    let fake = Array("\u{1B}_rex1;999;{\"type\":\"resize\",\"cols\":1,\"rows\":1}\u{1B}\\".utf8)
    var p = TerminalStreamParser(nonce: nonce)
    let summary = summarize(try p.feed(snap + rex(resizeJSON) + fake))
    #expect(summary.last == SummaryItem(type: "vt", offset: snap.count + rex(resizeJSON).count, length: fake.count))
}

@Test func waitsForTerminator() throws {
    let whole = rex(resizeJSON)
    var p = TerminalStreamParser(nonce: nonce)
    #expect(try p.feed(snap + whole.dropLast()) == [.snapshot(offset: 0, bytes: snap)])
    #expect(p.buffered == whole.count - 1)
    #expect(try p.feed(whole.suffix(1)) == [.message(offset: snap.count, payload: json(resizeJSON))])
    #expect(p.buffered == 0)
}

@Test func badJSONThrows() {
    var p = TerminalStreamParser(nonce: nonce)
    #expect(throws: ProtocolViolation.self) { try p.feed(marker + Array("{not json".utf8) + st) }
}

@Test func messageWithoutTypeThrows() {
    var p = TerminalStreamParser(nonce: nonce)
    #expect(throws: ProtocolViolation.self) { try p.feed(marker + Array("[]".utf8) + st) }
}

@Test func parseChunksChecksSizes() {
    #expect(throws: ProtocolViolation.self) { try parseChunks(nonce: nonce, data: stream, sizes: [1]) }
}

@Test func nonceMustMatchExactly() throws {
    var short = TerminalStreamParser(nonce: 12)
    #expect(summarize(try short.feed(Array("x".utf8) + rex(exitedJSON, nonce: 123))).allSatisfy { $0.type == "snapshot" })
    var long = TerminalStreamParser(nonce: 123)
    #expect(summarize(try long.feed(Array("x".utf8) + rex(exitedJSON, nonce: 12))).allSatisfy { $0.type == "snapshot" })
}

private struct LCG: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state
    }
}

@Test func randomChunkingsAgree() throws {
    // ESCs everywhere, prefix/superset nonces, partial markers, back-to-back messages.
    let n: UInt64 = 123
    var data = Array("GHOSTSNP".utf8) + [0x1B, 0x1B, 0x5F, 0x1B, 0x5C] + Array("\u{1B}_rex1;\u{1B}_rex1;12".utf8)
    data += rex(#"{"type":"resize","cols":80}"#, nonce: n)
    data += rex(#"{"type":"theme","s":"a\\b"}"#, nonce: n)
    data += rex(#"{"type":"x"}"#, nonce: 12) + rex(#"{"type":"x"}"#, nonce: 1234)
    data += Array("\u{1B}_rex1;123".utf8) + [0x1B]
    data += rex(exitedJSON, nonce: n)
    data += [0x1B, 0x1B, 0x1B]

    var whole = TerminalStreamParser(nonce: n)
    let reference = summarize(try whole.feed(data))
    #expect(reference.filter { $0.type == "message" }.count == 3)
    var rng = LCG(state: 42)
    for _ in 0..<1000 {
        var sizes: [Int] = []
        var left = data.count
        while left > 0 {
            let k = Int.random(in: 1...min(left, 9), using: &rng)
            sizes.append(k)
            left -= k
        }
        let (events, buffered) = try parseChunks(nonce: n, data: data, sizes: sizes)
        #expect(summarize(events) == reference, "sizes \(sizes)")
        #expect(buffered == whole.buffered)
    }
}

/// A message whose length from ESC up to the terminator is maxPendingMessage + extra.
private func capMessage(extra: Int) -> [UInt8] {
    let shell = rex(#"{"type":"x","p":""}"#)
    let pad = TerminalStreamParser.maxPendingMessage + extra - (shell.count - st.count)
    return rex(#"{"type":"x","p":""# + String(repeating: "a", count: pad) + #""}"#)
}

private func chunkings(of msg: [UInt8]) -> [[Int]] {
    let chunks = stride(from: 0, to: msg.count, by: 65536).map { min(65536, msg.count - $0) }
    return [[msg.count], chunks, [msg.count - 1, 1]]
}

@Test func capIsSplitInvariant() throws {
    let over = capMessage(extra: 1)
    for sizes in chunkings(of: over) {
        #expect(throws: ProtocolViolation.self, "sizes \(sizes)") { try parseChunks(nonce: nonce, data: over, sizes: sizes) }
    }
    let atCap = capMessage(extra: 0)
    for sizes in chunkings(of: atCap) {
        let (events, buffered) = try parseChunks(nonce: nonce, data: atCap, sizes: sizes)
        #expect(summarize(events).map(\.type) == ["message"], "sizes \(sizes)")
        #expect(buffered == 0)
    }
}
