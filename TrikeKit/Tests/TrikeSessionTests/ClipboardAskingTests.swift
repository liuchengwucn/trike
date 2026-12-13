import Testing
import TrikeSession

private typealias Asking = ClipboardAsking<String>
private let t0 = ContinuousClock.now

private func at(_ ms: Int) -> ContinuousClock.Instant { t0 + .milliseconds(ms) }

@Test func showsOneAtATimeWithAGap() {
    var asking = Asking()
    #expect(asking.ask(pane: "a", kind: .paste, waiter: "p1", ready: true, now: at(0)) == .asked(id: 1))
    #expect(asking.ask(pane: "b", kind: .paste, waiter: "p2", ready: true, now: at(0)) == .asked(id: 2))
    #expect(asking.promote(now: at(0)) == .shown(id: 1))
    #expect(asking.promote(now: at(0)) == .idle)  // one shown
    let answered = asking.answer(1, allow: true, now: at(1000))
    #expect(answered?.waiters == ["p1"] && answered?.answer == .allow)
    // The next waits for the gap after the dismissal.
    #expect(asking.promote(now: at(1100)) == .wait(.milliseconds(300)))
    #expect(asking.promote(now: at(1400)) == .shown(id: 2))
}

@Test func questionArrivingDuringTheGapIsNotLost() {
    var asking = Asking()
    _ = asking.ask(pane: "a", kind: .paste, waiter: "p1", ready: true, now: at(0))
    _ = asking.promote(now: at(0))
    _ = asking.answer(1, allow: false, now: at(100))
    // Arrives 50 ms after the dismissal with nothing shown: still delayed, still there.
    #expect(asking.ask(pane: "b", kind: .paste, waiter: "p2", ready: true, now: at(150)) == .asked(id: 2))
    #expect(asking.promote(now: at(150)) == .wait(.milliseconds(350)))
    #expect(asking.current == nil && asking.waiting.count == 1)
    #expect(asking.promote(now: at(500)) == .shown(id: 2))
}

@Test func waitsUntilReady() {
    var asking = Asking()
    #expect(asking.ask(pane: "a", kind: .read, waiter: "r1", ready: false, now: at(0)) == .asked(id: 1))
    _ = asking.ask(pane: "b", kind: .paste, waiter: "p1", ready: true, now: at(0))
    #expect(asking.promote(now: at(0)) == .idle)  // in order: the read is first
    asking.markReady(1)
    #expect(asking.promote(now: at(10)) == .shown(id: 1))
}

@Test func waitsWhileCovered() {
    var asking = Asking()
    _ = asking.ask(pane: "a", kind: .read, waiter: "r1", ready: true, now: at(0))
    // Something is presented over the page: nothing is shown, the question keeps waiting.
    #expect(asking.promote(now: at(0), covered: true) == .covered)
    #expect(asking.current == nil && asking.waiting.count == 1)
    // A read joining meanwhile shares the decision.
    #expect(asking.ask(pane: "a", kind: .read, waiter: "r2", ready: true, now: at(100)) == .joined(id: 1))
    #expect(asking.promote(now: at(5000)) == .shown(id: 1))
    #expect(asking.promote(now: at(5000), covered: true) == .idle)  // one shown
    // Uncovered after the answer timeout: the answer is dropped.
    #expect(asking.answer(1, allow: true, now: at(31_000))?.answer == .drop)
    // Nothing waiting: covered or not, idle.
    #expect(asking.promote(now: at(32_000), covered: true) == .idle)
}

@Test func duplicateReadsShareOneDecision() {
    var asking = Asking()
    _ = asking.ask(pane: "a", kind: .read, waiter: "r1", ready: true, now: at(0))
    #expect(asking.ask(pane: "a", kind: .read, waiter: "r2", ready: false, now: at(0)) == .joined(id: 1))
    _ = asking.promote(now: at(0))
    #expect(asking.ask(pane: "a", kind: .read, waiter: "r3", ready: false, now: at(10)) == .joined(id: 1))
    // Another pane's read is its own question.
    #expect(asking.ask(pane: "b", kind: .read, waiter: "r4", ready: true, now: at(10)) == .asked(id: 2))
    let answered = asking.answer(1, allow: true, now: at(20))
    #expect(answered?.waiters == ["r1", "r2", "r3"] && answered?.answer == .allow)
}

@Test func refusedPaneIsLockedOutUntilInputOrTimeout() {
    var asking = Asking()
    _ = asking.ask(pane: "a", kind: .read, waiter: "r1", ready: true, now: at(0))
    _ = asking.promote(now: at(0))
    #expect(asking.answer(1, allow: false, now: at(100))?.answer == .refuse)
    // The program asks again at once: refused without asking.
    #expect(asking.ask(pane: "a", kind: .read, waiter: "r2", ready: true, now: at(150)) == .refused)
    #expect(asking.waiting.isEmpty)
    // Other panes, and pastes in the same pane, are still asked.
    #expect(asking.ask(pane: "b", kind: .read, waiter: "r3", ready: true, now: at(150)) == .asked(id: 2))
    #expect(asking.ask(pane: "a", kind: .paste, waiter: "p1", ready: true, now: at(150)) == .asked(id: 3))
    // Input to the pane lifts it.
    asking.noteInput(pane: "a")
    #expect(asking.ask(pane: "a", kind: .read, waiter: "r4", ready: true, now: at(200)) == .asked(id: 4))

    var timed = Asking()
    _ = timed.ask(pane: "a", kind: .read, waiter: "r1", ready: true, now: at(0))
    _ = timed.promote(now: at(0))
    _ = timed.answer(1, allow: false, now: at(0))
    #expect(timed.ask(pane: "a", kind: .read, waiter: "r2", ready: true, now: at(29_000)) == .refused)
    #expect(timed.ask(pane: "a", kind: .read, waiter: "r3", ready: true, now: at(30_000)) == .asked(id: 2))
}

@Test func lateAllowIsDropped() {
    var asking = Asking()
    _ = asking.ask(pane: "a", kind: .read, waiter: "r1", ready: true, now: at(0))
    _ = asking.promote(now: at(0))
    #expect(asking.answer(1, allow: true, now: at(31_000))?.answer == .drop)
    // A late paste is the user's own: it goes ahead.
    _ = asking.ask(pane: "a", kind: .paste, waiter: "p1", ready: true, now: at(31_000))
    _ = asking.promote(now: at(32_000))
    #expect(asking.answer(2, allow: true, now: at(70_000))?.answer == .allow)
    #expect(asking.answer(2, allow: true, now: at(70_000)) == nil)  // answered once
}

@Test func closedPanesQuestionsAreRemoved() {
    var asking = Asking()
    _ = asking.ask(pane: "a", kind: .read, waiter: "r1", ready: true, now: at(0))
    _ = asking.ask(pane: "b", kind: .read, waiter: "r2", ready: true, now: at(0))
    _ = asking.ask(pane: "a", kind: .paste, waiter: "p1", ready: true, now: at(0))
    _ = asking.promote(now: at(0))
    let removed = asking.remove(keeping: ["b"], now: at(100))
    #expect(removed.map(\.id) == [1, 3])
    #expect(asking.current == nil)
    #expect(asking.promote(now: at(200)) == .wait(.milliseconds(300)))
    #expect(asking.promote(now: at(500)) == .shown(id: 2))
    #expect(asking.remove(keeping: [], now: at(600)).map(\.id) == [2])
}

@Test func lateRefusalIsDroppedButStillLocksOut() {
    var asking = Asking()
    _ = asking.ask(pane: "a", kind: .read, waiter: "r1", ready: true, now: at(0))
    _ = asking.promote(now: at(0))
    #expect(asking.answer(1, allow: false, now: at(31_000))?.answer == .drop)
    #expect(asking.ask(pane: "a", kind: .read, waiter: "r2", ready: true, now: at(31_100)) == .refused)
}

@Test func markReadyTellsWhetherStillWaiting() {
    var asking = Asking()
    _ = asking.ask(pane: "a", kind: .read, waiter: "r1", ready: false, now: at(0))
    _ = asking.remove(keeping: [], now: at(10))
    #expect(asking.markReady(1) == false)
    _ = asking.ask(pane: "a", kind: .read, waiter: "r2", ready: false, now: at(20))
    #expect(asking.markReady(2) == true)
}

@Test func paneNameIsCleanedUp() {
    #expect(ClipboardPaneName.sanitize(nil) == nil)
    #expect(ClipboardPaneName.sanitize("  \u{200B}\u{202E} \t") == nil)
    #expect(ClipboardPaneName.sanitize("~/src  —  vim") == "~/src — vim")
    // Bidi overrides, zero-width characters and quotes are dropped; controls become spaces.
    #expect(ClipboardPaneName.sanitize("a\u{202E}b\u{200D}c“d”\"e'「f」\u{07}g\ng") == "abcdef g g")
    let long = ClipboardPaneName.sanitize(String(repeating: "x", count: 40))
    #expect(long == String(repeating: "x", count: 31) + "…")
    #expect(long?.count == ClipboardPaneName.maxLength)
}
