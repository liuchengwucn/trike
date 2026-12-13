import Testing
import TrikeProtocol

@testable import TrikeSession

@Test func summarizeBlockedBeatsWorkingAndDone() {
    let status = BlockStatus.summarize([
        "": ProgramStatus(state: .working), "a": ProgramStatus(state: .blocked, kind: .permission, msg: "ok?"),
        "b": ProgramStatus(state: .done),
    ])
    #expect(status?.state == .blocked)
    #expect(status?.kind == .permission)
    #expect(status?.text == "ok?")
    #expect(status?.message == "ok?")
}

@Test func summarizeMessageIsMsgOnlyNeverTitle() {
    let status = BlockStatus.summarize(["": ProgramStatus(state: .blocked, title: "⠋ claude")])
    #expect(status?.text == "⠋ claude")
    #expect(status?.message == nil)
}

@Test func summarizeOnlyIdleIsNil() {
    #expect(BlockStatus.summarize([:]) == nil)
    #expect(BlockStatus.summarize(["": ProgramStatus(state: .idle)]) == nil)
}

@Test func unknownStateCountsAsIdle() {
    let record: JSONValue = ["state": "frobnicating"]
    #expect(ProgramStatus(record: record).state == .idle)
    #expect(BlockStatus.summarize(["": ProgramStatus(record: record)]) == nil)
}

@Test func unknownKindIsNil() {
    let record: JSONValue = ["state": "blocked", "kind": "weird"]
    #expect(ProgramStatus(record: record).kind == nil)
}

@Test func outOfRangeProgressIsNil() {
    #expect(ProgramStatus(record: ["state": "working", "progress": 150]).progress == nil)
    #expect(ProgramStatus(record: ["state": "working", "progress": 40]).progress == 40)
}

@Test func textFallsBackToTitle() {
    let status = BlockStatus.summarize(["": ProgramStatus(record: ["state": "working", "title": " Build "])])
    #expect(status?.text == "Build")
}

@Test func rootRecordWinsAmongEquals() {
    let status = BlockStatus.summarize([
        "z": ProgramStatus(state: .working, msg: "child"), "": ProgramStatus(state: .working, msg: "root"),
    ])
    #expect(status?.text == "root")
}

@Test func blockedWatcherQuietAdoptsSet() {
    var watcher = BlockedWatcher()
    #expect(watcher.update(blocked: ["a"], quiet: true).isEmpty)
    #expect(watcher.update(blocked: ["a", "b"], quiet: false) == ["b"])
}

@Test func blockedWatcherReportsReturningBlock() {
    var watcher = BlockedWatcher()
    #expect(watcher.update(blocked: ["a"], quiet: false) == ["a"])
    #expect(watcher.update(blocked: [], quiet: false).isEmpty)
    #expect(watcher.update(blocked: ["a"], quiet: false) == ["a"])
}
