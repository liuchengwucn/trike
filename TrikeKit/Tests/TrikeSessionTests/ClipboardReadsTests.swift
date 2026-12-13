import Testing
import TrikeSession

private func b(_ s: String) -> [UInt8] { Array(s.utf8) }
private let esc = "\u{1B}"

@Test func findsReadsWithEitherTerminator() {
    var scanner = ClipboardReadScanner()
    #expect(scanner.scan(b("plain \(esc)[1mtext\(esc)[0m\r\n")) == [])
    #expect(scanner.scan(b("a\(esc)]52;c;?\u{07}b")) == ["c"])
    #expect(scanner.scan(b("\(esc)]52;;?\(esc)\\")) == [""])
    #expect(scanner.scan(b("\(esc)]52;p;?\u{07}\(esc)]52;s0;?\(esc)\\")) == ["p", "s0"])
    // ST of a title, then a read.
    #expect(scanner.scan(b("\(esc)]0;title\(esc)\\\(esc)]52;c;?\(esc)\\")) == ["c"])
}

@Test func ignoresWritesAndOtherSequences() {
    for other in [
        "\(esc)]52;c;aGVsbG8=\u{07}", "\(esc)]52;c;??\u{07}", "\(esc)]11;?\u{07}", "\(esc)]0;52;c;?\u{07}",
        "\(esc)]52;C;?\u{07}", "\(esc)]52;c;?\u{18}\u{07}", "]52;c;?\u{07}", "\(esc)P52;c;?\(esc)\\",
    ] {
        var scanner = ClipboardReadScanner()
        #expect(scanner.scan(b(other)) == [], "\(other.debugDescription)")
    }
}

@Test func everySplitPointFindsTheSameReads() {
    let stream = b("a\(esc)]2;t\u{07}b\(esc)]52;c;?\u{07}c\(esc)]52;c;aGk=\u{07}d\(esc)]52;p;?\(esc)\\e")
    for i in 0...stream.count {
        var scanner = ClipboardReadScanner()
        let reads = scanner.scan(Array(stream[..<i])) + scanner.scan(Array(stream[i...]))
        #expect(reads == ["c", "p"], "split at \(i)")
    }
}

@Test func answerIsBase64InOSC52() {
    #expect(ClipboardReadScanner.answer(selection: "c", text: "hello") == b("\(esc)]52;c;aGVsbG8=\(esc)\\"))
    #expect(ClipboardReadScanner.answer(selection: "", text: "你好") == b("\(esc)]52;c;5L2g5aW9\(esc)\\"))
    #expect(ClipboardReadScanner.answer(selection: "p", text: nil) == b("\(esc)]52;p;\(esc)\\"))
    // The answer passes the reply filter (its only OSC let through).
    var filter = ReplyFilter()
    let answer = ClipboardReadScanner.answer(selection: "c", text: "hello")
    #expect(filter.filter(answer) + filter.flush() == answer)
}

@Test func scannerEdgeCases() {
    func reads(_ text: String) -> [String] {
        var scanner = ClipboardReadScanner()
        return scanner.scan(b(text))
    }
    // An OSC too long to be a read, even though it ends in `;?`.
    #expect(reads("\(esc)]52;\(String(repeating: "c", count: 30));?\u{07}") == [])
    // A doubled ESC still starts the sequence.
    #expect(reads("\(esc)\(esc)]52;c;?\u{07}") == ["c"])
    // CAN abandons the first sequence; the read after it in the same chunk counts.
    #expect(reads("\(esc)]52;c\u{18}x\(esc)]52;c;?\u{07}") == ["c"])
    // Several selections.
    #expect(reads("\(esc)]52;pc;?\u{07}") == ["pc"])
    // A new scanner (a new screen) forgets a sequence the old one was in.
    var scanner = ClipboardReadScanner()
    #expect(scanner.scan(b("\(esc)]52;c;")) == [])
    scanner = ClipboardReadScanner()
    #expect(scanner.scan(b("?\u{07}")) == [])
}
