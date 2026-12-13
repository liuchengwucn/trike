import Testing
import TrikeSession

private let start = "\u{1B}[200~"
private let end = "\u{1B}[201~"

@Test func singleLineSubmit() {
    #expect(InputEncoder.encode("ls -la", submit: true) == start + "ls -la" + end + "\r")
}

@Test func singleLinePasteOnly() {
    #expect(InputEncoder.encode("ls -la", submit: false) == start + "ls -la" + end)
}

@Test func newlinesBecomeCarriageReturns() {
    #expect(InputEncoder.encode("a\nb\r\nc\rd", submit: true) == start + "a\rb\rc\rd" + end + "\r")
}

@Test func pasteEndMarkerIsRemoved() {
    #expect(InputEncoder.encode("x\u{1B}[201~y", submit: false) == start + "xy" + end)
    // Removing one marker must not leave another behind.
    #expect(InputEncoder.encode("\u{1B}[20\u{1B}[201~1~z", submit: false) == start + "z" + end)
}

@Test func otherControlCharactersStay() {
    #expect(InputEncoder.encode("\u{1B}[31mred\u{03}", submit: false) == start + "\u{1B}[31mred\u{03}" + end)
}

@Test func emptyText() {
    #expect(InputEncoder.encode("", submit: true) == "\r")
    #expect(InputEncoder.encode("", submit: false) == "")
}

@Test func utf8SplitKeepsIncompleteTail() {
    let bytes = Array("a你".utf8)
    #expect(splitIncompleteUTF8(Array(bytes.dropLast())) == (Array("a".utf8), Array(bytes[1..<3])))
    #expect(splitIncompleteUTF8(bytes) == (bytes, []))
}
