import Testing
import TrikeSession

private func b(_ s: String) -> [UInt8] { Array(s.utf8) }
private let esc = "\u{1B}"
private let st = "\u{1B}\\"

/// Real replies a local Ghostty gave to a remote nvim's startup queries, plus the reports
/// libghostty's `receiveReplay` cannot suppress (in-band size, color scheme).
private let replies: [String] = [
    "\(esc)[?2026;2$y",  // DECRPM (private)
    "\(esc)[12;2$y",  // DECRPM (ANSI)
    "\(esc)P1$r0m\(st)",  // DECRQSS reply
    "\(esc)P1+r544e=787465726d\(st)",  // XTGETTCAP reply
    "\(esc)[?0u",  // kitty keyboard flags
    "\(esc)[?62;22;52c",  // DA1
    "\(esc)[>1;10;0c",  // DA2
    "\(esc)]11;rgb:2828/2c2c/3434\(st)",  // OSC 11 background, ST-terminated
    "\(esc)]10;rgb:d0d0/d0d0/d0d0\u{07}",  // OSC 10 foreground, BEL-terminated
    "\(esc)[0n",  // DSR status
    "\(esc)[48;73;292;2044;2044t",  // in-band size report
    "\(esc)[?997;1n",  // color scheme report
    "\(esc)[?999;1n",
    "\(esc)[24;80R",  // CPR
]

/// User input that must pass unchanged.
private let keys: [String] = [
    "ls -la\r",
    "\(esc)OD",  // left arrow, application cursor mode
    "\(esc)[A",  // up arrow
    "\(esc)[105;5u",  // kitty CSI-u: Ctrl-i
    "\(esc)[105;1:3u",  // kitty key release
    "\(esc)[1;1:1D",  // kitty arrow press event
    "\(esc)[200~pasted\rtext\(esc)[201~",  // bracketed paste
    "\(esc)[<0;10;5M\(esc)[<0;10;5m",  // SGR mouse press/release
    "\(esc)[I\(esc)[O",  // focus in/out
    "\(esc)[1;5R",  // Ctrl-F3 (looks like a CPR on row 1)
    "\u{1D}",  // Ctrl-]
    "\(esc)[3~",  // Delete
    "你好",
    "\(esc)",  // the Escape key on its own
]

@Test func dropsEveryReply() {
    for reply in replies {
        var filter = ReplyFilter()
        #expect(filter.filter(b(reply)) + filter.flush() == [], "\(reply.debugDescription)")
        #expect(filter.droppedReplies == 1, "\(reply.debugDescription)")
    }
}

@Test func keepsEveryKey() {
    for key in keys {
        var filter = ReplyFilter()
        #expect(filter.filter(b(key)) + filter.flush() == b(key), "\(key.debugDescription)")
        #expect(filter.droppedReplies == 0, "\(key.debugDescription)")
    }
}

@Test func mixedStreamKeepsOnlyKeys() {
    var filter = ReplyFilter()
    let mixed = zip(keys, replies).flatMap { b($0.0) + b($0.1) }
    let expected = keys.prefix(replies.count).flatMap { b($0) }
    #expect(filter.filter(mixed) + filter.flush() == expected)
}

@Test func everySplitPointGivesSameResult() {
    let stream = zip(keys, replies).flatMap { b($0.0) + b($0.1) } + b(keys.last!)
    var whole = ReplyFilter()
    let expected = whole.filter(stream) + whole.flush()
    for i in 0...stream.count {
        var filter = ReplyFilter()
        let out = filter.filter(Array(stream[..<i])) + filter.filter(Array(stream[i...])) + filter.flush()
        #expect(out == expected, "split at \(i)")
    }
}

@Test func holdsIncompleteSequenceUntilFlush() {
    var filter = ReplyFilter()
    #expect(filter.filter(b("a\(esc)[?62;2")) == b("a"))
    #expect(filter.pendingFlushDelay == .milliseconds(50))
    #expect(filter.filter(b("2c")) == [])  // completed: a DA1 reply
    #expect(filter.pendingFlushDelay == nil)

    #expect(filter.filter(b("\(esc)]11;rgb")) == [])
    #expect(filter.pendingFlushDelay == .seconds(1))
    // Nothing completed it (e.g. Alt-]): sent on as typed.
    #expect(filter.flush() == b("\(esc)]11;rgb"))

    #expect(filter.filter(b(esc)) == [])  // a lone ESC waits for one flush delay
    #expect(filter.flush() == b(esc))
}

@Test func flushTypedReleasesOnlyKeys() {
    var filter = ReplyFilter()
    #expect(filter.filter(b(esc)) == [])
    #expect(filter.flushTyped() == b(esc))  // the Escape key
    #expect(filter.pendingFlushDelay == nil)

    #expect(filter.filter(b("\(esc)[<0;12")) == [])
    #expect(filter.flushTyped() == b("\(esc)[<0;12"))  // SGR mouse: never a reply

    // The start of a reply stays held, and is dropped once it completes.
    for partial in ["\(esc)]11;rgb:0000/", "\(esc)P>|ghost", "\(esc)[?62;", "\(esc)["] {
        var filter = ReplyFilter()
        #expect(filter.filter(b(partial)) == [])
        #expect(filter.flushTyped() == [])
        #expect(filter.pendingFlushDelay != nil)
    }
    #expect(filter.filter(b("\(esc)]11;rgb:0000/")) == [])
    #expect(filter.flushTyped() == [])
    #expect(filter.filter(b("0000/0000\(st)")) == [])
    #expect(filter.droppedReplies == 1)
}

/// The clipboard's answer to a program's OSC 52 read is passed on (the app sends it only after the
/// user allowed the read), whatever the terminator and even past the hold cap.
@Test func passesClipboardAnswer() {
    let long = String(repeating: "QUJD", count: 2000)
    let answers = [
        "\(esc)]52;c;aGVsbG8=\(st)", "\(esc)]52;c;aGVsbG8=\u{07}", "\(esc)]52;c;\(st)", "\(esc)]52;c;\(long)\(st)",
    ]
    for answer in answers {
        var filter = ReplyFilter()
        #expect(filter.filter(b(answer)) + filter.flush() == b(answer))
        #expect(filter.droppedReplies == 0)
    }
    // Split anywhere, it still goes through whole, between replies that are dropped.
    let stream = b(replies[7] + "\(esc)]52;c;aGVsbG8=\(st)" + replies[0])
    for i in 0...stream.count {
        var filter = ReplyFilter()
        let out = filter.filter(Array(stream[..<i])) + filter.filter(Array(stream[i...])) + filter.flush()
        #expect(out == b("\(esc)]52;c;aGVsbG8=\(st)"), "split at \(i)")
    }
}

@Test func userInputExcludesRepliesAndFocusReports() {
    for reply in replies { #expect(!isUserInput(b(reply)), "\(reply)") }
    #expect(!isUserInput(b(replies.joined())))
    for key in keys where key != "\(esc)[I\(esc)[O" { #expect(isUserInput(b(key)), "\(key)") }
    #expect(!isUserInput(b("\(esc)[I")) && !isUserInput(b("\(esc)[O")) && !isUserInput(b("\(esc)[I\(esc)[O")))
    #expect(!isUserInput(b("\(esc)]52;c;aGk=\u{07}")))  // a clipboard answer
    #expect(!isUserInput(b("\(esc)[?62;")))  // the start of a reply split across writes
    #expect(!isUserInput([]))
    #expect(isUserInput(b("a")))
    #expect(isUserInput(b(esc)))  // the Escape key
    #expect(isUserInput(b("\(esc)[A")))  // an arrow key
    #expect(isUserInput(b("\(esc)[200~hi\(esc)[201~")))  // a bracketed paste
    #expect(isUserInput(b("\(esc)[<0;10;5M")))  // an SGR mouse press
    #expect(isUserInput(b("\(esc)[I" + "x")))  // a focus report, then a key
    #expect(isUserInput(b("\(esc)[0n" + "\r")))  // a reply, then Return
}
