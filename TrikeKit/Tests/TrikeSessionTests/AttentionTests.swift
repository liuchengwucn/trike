import Foundation
import Testing

@testable import TrikeSession

private let ask = BlockStatus(state: .blocked, kind: .permission, text: "Run rm?", message: "Run rm?")

@Test func sameRequestRaisedOnce() {
    var ledger = AttentionLedger()
    #expect(ledger.observe(["a": ask], complete: true).raised == ["a"])
    #expect(ledger.observe(["a": ask], complete: true).raised.isEmpty)
    #expect(ledger.observe(["a": ask, "b": BlockStatus(state: .working)], complete: false).raised.isEmpty)
    #expect(ledger.pending == ["a"])
}

@Test func changedMessageRaisedAgain() {
    var ledger = AttentionLedger()
    _ = ledger.observe(["a": ask], complete: true)
    let next = BlockStatus(state: .blocked, kind: .permission, text: "Run ls?", message: "Run ls?")
    #expect(ledger.observe(["a": next], complete: true).raised == ["a"])
    let question = BlockStatus(state: .blocked, kind: .question, text: "Run ls?", message: "Run ls?")
    #expect(ledger.observe(["a": question], complete: true).raised == ["a"])
    let failed = BlockStatus(state: .error, kind: .question, text: "Run ls?", message: "Run ls?")
    #expect(ledger.observe(["a": failed], complete: true).raised == ["a"])
}

@Test func titleOnlyChangeWithoutMessageNotRaised() {
    // No msg: the display text falls back to the (animated) title, but the stamp uses only `message`.
    var ledger = AttentionLedger()
    let first = BlockStatus.summarize(["": ProgramStatus(state: .blocked, kind: .permission, title: "⠋ claude")])!
    let second = BlockStatus.summarize(["": ProgramStatus(state: .blocked, kind: .permission, title: "⠙ claude")])!
    #expect(first.text != second.text)
    #expect(first.message == nil)
    #expect(ledger.observe(["a": first], complete: true).raised == ["a"])
    #expect(ledger.observe(["a": second], complete: true).raised.isEmpty)
    #expect(ledger.pending == ["a"])
}

@Test func titleOnlyChangeNotRaised() {
    var ledger = AttentionLedger()
    let first = BlockStatus.summarize(["": ProgramStatus(state: .blocked, kind: .permission, msg: "ok?", title: "⠋ claude")])!
    let second = BlockStatus.summarize(["": ProgramStatus(state: .blocked, kind: .permission, msg: "ok?", title: "⠙ claude")])!
    #expect(ledger.observe(["a": first], complete: true).raised == ["a"])
    #expect(ledger.observe(["a": second], complete: true).raised.isEmpty)
    // Progress is not part of the stamp either.
    var progressed = second
    progressed.progress = 40
    #expect(ledger.observe(["a": progressed], complete: true).raised.isEmpty)
}

@Test func settledWhenBackToWorking() {
    var ledger = AttentionLedger()
    _ = ledger.observe(["a": ask], complete: true)
    let result = ledger.observe(["a": BlockStatus(state: .working)], complete: false)
    #expect(result.settled == ["a"])
    #expect(result.raised.isEmpty)
    #expect(ledger.pending.isEmpty)
    // The same request afterwards is news again.
    #expect(ledger.observe(["a": ask], complete: true).raised == ["a"])
}

@Test func workingAndDoneNeverRaised() {
    var ledger = AttentionLedger()
    let result = ledger.observe(["a": BlockStatus(state: .working), "b": BlockStatus(state: .done)], complete: true)
    #expect(result.raised.isEmpty)
    #expect(result.settled.isEmpty)
}

@Test func absentButIncompleteNotSettled() {
    var ledger = AttentionLedger()
    _ = ledger.observe(["a": ask], complete: true)
    let result = ledger.observe(["b": BlockStatus(state: .working)], complete: false)
    #expect(result.settled.isEmpty)
    #expect(ledger.pending == ["a"])
}

@Test func absentAndCompleteSettled() {
    var ledger = AttentionLedger()
    _ = ledger.observe(["a": ask, "b": ask], complete: true)
    let result = ledger.observe(["b": ask], complete: true)
    #expect(result.settled == ["a"])
    #expect(result.raised.isEmpty)
    #expect(ledger.pending == ["b"])
}

// MARK: - UnreadLedger

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
private let key = "\(UUID().uuidString)/s1/w1"

@Test func unreadFollowsNewsAndSeenOrdering() {
    var ledger = UnreadLedger()
    #expect(!ledger.isUnread(windowKey: key))
    ledger.markSeen(windowKey: key, at: t0, now: t0)
    #expect(!ledger.isUnread(windowKey: key))
    ledger.noteNews(windowKey: key, at: t0 + 10, now: t0 + 10)
    #expect(ledger.isUnread(windowKey: key))
    ledger.markSeen(windowKey: key, at: t0 + 20, now: t0 + 20)
    #expect(!ledger.isUnread(windowKey: key))
    // News older than the last look is not unread.
    ledger.noteNews(windowKey: key, at: t0 + 15, now: t0 + 30)
    #expect(!ledger.isUnread(windowKey: key))
    // News at the same instant as the look counts as seen.
    ledger.noteNews(windowKey: key, at: t0 + 20, now: t0 + 30)
    #expect(!ledger.isUnread(windowKey: key))
    #expect(!ledger.isUnread(windowKey: "other"))
}

@Test func markUnreadReadsUnreadUntilSeen() {
    var ledger = UnreadLedger()
    ledger.markUnread(windowKey: key, now: t0)
    #expect(ledger.isUnread(windowKey: key))
    ledger.markSeen(windowKey: key, at: t0 + 1, now: t0 + 1)
    #expect(!ledger.isUnread(windowKey: key))
    ledger.noteNews(windowKey: key, at: t0 + 2, now: t0 + 2)
    ledger.markSeen(windowKey: key, at: t0 + 3, now: t0 + 3)
    ledger.markUnread(windowKey: key, now: t0 + 4)
    #expect(ledger.isUnread(windowKey: key))
}

@Test func unreadEntriesExpireAfterSevenDays() {
    var ledger = UnreadLedger()
    ledger.noteNews(windowKey: key, at: t0, now: t0)
    ledger.markUnread(windowKey: "marked", now: t0 + 60)
    #expect(ledger.isUnread(windowKey: key))
    // Six days later both survive (a marked-unread entry is not dropped for its old news date).
    ledger.noteNews(windowKey: "w2", at: t0 + 6 * 86_400, now: t0 + 6 * 86_400)
    #expect(ledger.isUnread(windowKey: key))
    #expect(ledger.isUnread(windowKey: "marked"))
    // Past seven days the untouched entries go.
    ledger.markSeen(windowKey: "w3", at: t0 + 7 * 86_400 + 120, now: t0 + 7 * 86_400 + 120)
    #expect(!ledger.isUnread(windowKey: key))
    #expect(!ledger.isUnread(windowKey: "marked"))
    #expect(ledger.isUnread(windowKey: "w2"))
}

@Test func unreadLedgerRoundTripsThroughJSON() throws {
    var ledger = UnreadLedger()
    ledger.noteNews(windowKey: key, at: t0, now: t0)
    ledger.markUnread(windowKey: "marked", now: t0)
    let decoded = try JSONDecoder().decode(UnreadLedger.self, from: JSONEncoder().encode(ledger))
    #expect(decoded.isUnread(windowKey: key))
    #expect(decoded.isUnread(windowKey: "marked"))
    #expect(decoded.entries == ledger.entries)
}
