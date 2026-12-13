import Foundation
import Testing
import TrikeProtocol

@testable import TrikeSession

private let terminal: JSONValue = "com.superlogical.terminal"

/// One session `session:a`: window `w1` ("main") holds `block:1`, window `w2` holds `block:2`.
/// Titles are `title-<block>`; `block:2` reports `working` as `claude-code` from inside ssh.
/// Foreground processes: `-zsh` in `block:1`, `ssh` in `block:2`; working directories
/// `/Users/me/<block number>`.
private func liveServer(_ method: String, _ payload: JSONValue) async throws -> JSONValue {
    switch method {
    case "session.list":
        return ["sessions": [["session_id": "session:a", "label": "work"]]]
    case "session.list_blocks":
        return [
            "blocks": [
                ["block_id": "block:2", "label": "shell", "creator_name": terminal],
                ["block_id": "block:1", "label": "shell", "creator_name": terminal],
            ]
        ]
    case "session.view":
        return liveView(mainLabel: "main")
    case "com.superlogical.terminal.title":
        return ["title": .string("title-\(payload["block_id"]?.stringValue ?? "?")")]
    case "com.superlogical.terminal.program_status":
        if payload["block_id"] == "block:2" {
            return ["records": [["state": "working", "msg": "building", "app": "claude-code", "effective_app": "claude-code"]]]
        }
        return ["records": []]
    case "com.superlogical.terminal.process":
        let foreground: JSONValue =
            payload["block_id"] == "block:2" ? ["pid": 2, "name": "ssh", "argv0": "ssh"] : ["pid": 1, "name": "zsh", "argv0": "-zsh"]
        return ["last_exit": nil, "foreground": foreground, "ancestors": [], "home": "/Users/me"]
    case "com.superlogical.terminal.pwd":
        let number = payload["block_id"]?.stringValue?.split(separator: ":").last.map(String.init) ?? "?"
        return ["pwd": .string("file://mac.local/Users/me/\(number)"), "owner": ["pid": 1, "name": "zsh"]]
    default:
        return [:]
    }
}

private func liveView(mainLabel: String) -> JSONValue {
    [
        "revision": 1, "session_id": "session:a", "label": "work",
        "windows": [
            ["window_id": "w1", "label": .string(mainLabel), "layers": [["blocks": [["block_id": "block:1"]]]]],
            ["window_id": "w2", "label": "Window 0a1b2c3d", "layers": [["blocks": [["block_id": "block:2"]]]]],
        ],
    ]
}

/// Counts calls across tasks.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    /// The new count.
    func next() -> Int { lock.withLock { value += 1; return value } }
}

/// Keeps the newest update the live directory published.
@MainActor
private final class UpdateLog {
    private(set) var latest: LiveDirectoryUpdate?

    init(_ live: LiveDirectory) {
        let updates = live.updates
        Task { for await update in updates { self.latest = update } }
    }

    /// Waits for an update matching `predicate`; nil if none comes.
    func wait(_ predicate: @escaping (LiveDirectoryUpdate) -> Bool) async -> LiveDirectoryUpdate? {
        guard await eventually({ self.latest.map(predicate) ?? false }) else { return nil }
        return latest
    }
}

private func isSynced(_ update: LiveDirectoryUpdate) -> Bool {
    update.phase == .ready && update.model.blocks(sessionID: "session:a", me: update.clientID).allSatisfy { $0.title != nil }
}

/// A live directory over `EventControls` serving `liveServer`.
/// `make` builds connection n (1-based); the default serves `liveServer`.
@MainActor
private func makeLive(sleep: SizePolicy.Sleep? = nil, make: (@Sendable (Int) -> EventControl)? = nil)
    -> (LiveDirectory, EventControls, UpdateLog)
{
    let controls = EventControls(make ?? { _ in EventControl(liveServer) })
    let live = LiveDirectory(controls: controls, sleep: sleep ?? { _ in }, retryDelays: [.zero])
    return (live, controls, UpdateLog(live))
}

@MainActor
@Test func initialSyncListsBlocksInWindowOrderWithDetails() async throws {
    let (live, _, log) = makeLive()
    await live.start()
    let update = try #require(await log.wait(isSynced))
    let blocks = update.model.blocks(sessionID: "session:a", me: update.clientID)
    #expect(blocks.map(\.id) == ["block:1", "block:2"])
    #expect(blocks.map(\.windowID) == ["w1", "w2"])
    #expect(blocks.map(\.title) == ["title-block:1", "title-block:2"])
    #expect(blocks[0].status == nil)
    #expect(blocks[1].status?.state == .working)
    #expect(blocks[1].status?.text == "building")
    #expect(update.syncGeneration == 1)
    #expect(update.model.sessions().map(\.label) == ["work"])
    await live.stop()
}

@MainActor
@Test func statusEventMarksTheBlockBlocked() async throws {
    let (live, controls, log) = makeLive()
    await live.start()
    _ = try #require(await log.wait(isSynced))
    let control = try #require(await controls.current)
    await control.emit(
        blockEvent(
            "session:a", "block:1", "program_status_changed",
            ["id": "", "record": ["state": "blocked", "kind": "permission", "msg": "Apply?"]]))
    let update = try #require(
        await log.wait { $0.model.block(id: "block:1", me: nil)?.status?.state == .blocked })
    let status = try #require(update.model.block(id: "block:1", me: nil)?.status)
    #expect(status.kind == .permission)
    #expect(status.text == "Apply?")
    #expect(update.model.sessions()[0].counts.blocked == 1)
    #expect(update.model.blockedBlockIDs == ["block:1"])
    await live.stop()
}

@MainActor
@Test func structuralEventsRefetchTheLayoutOncePerDebounce() async throws {
    let sleeper = ManualSleeper()
    let (live, controls, log) = makeLive(sleep: sleeper.sleep)
    await live.start()
    _ = try #require(await log.wait(isSynced))
    let control = try #require(await controls.current)
    let viewsBefore = await control.count("session.view")
    #expect(viewsBefore == 1)

    await control.emit(sessionEvent("session:a", "window_created", ["window_id": "w3"]))
    await control.emit(sessionEvent("session:a", "window_label_changed", ["window_id": "w3", "label": "x"]))
    await control.emit(sessionEvent("session:a", "block_created", ["block_id": "block:3"]))
    // Events are handled in order: once this title shows, the three above have been handled.
    await control.emit(blockEvent("session:a", "block:1", "title_changed", ["title": "marker"]))
    _ = try #require(await log.wait { $0.model.block(id: "block:1", me: nil)?.title == "marker" })
    #expect(sleeper.pending == 1)
    #expect(await control.count("session.view") == viewsBefore)

    sleeper.fireAll()
    #expect(await eventually { await control.count("session.view") == viewsBefore + 1 })
    try await Task.sleep(for: .milliseconds(50))
    #expect(await control.count("session.view") == viewsBefore + 1)
    #expect(sleeper.pending == 0)
    await live.stop()
}

@MainActor
@Test func seqGapTriggersAFullSync() async throws {
    let (live, controls, log) = makeLive()
    await live.start()
    _ = try #require(await log.wait(isSynced))
    let control = try #require(await controls.current)
    #expect(await control.count("session.list") == 1)
    await control.emitRaw([
        "type": "event", "seq": 5, "payload": sessionEvent("session:a", "session_label_changed", ["label": "x"]),
    ])
    #expect(await eventually { await control.count("session.list") == 2 })
    let update = try #require(await log.wait { $0.syncGeneration == 2 && $0.phase == .ready })
    #expect(update.model.sessions().map(\.label) == ["work"])  // the list's label wins
    await live.stop()
}

@MainActor
@Test func reconnectsAndSyncsAgainAfterTheConnectionCloses() async throws {
    let (live, controls, log) = makeLive()
    await live.start()
    _ = try #require(await log.wait(isSynced))
    let first = try #require(await controls.current)
    await first.close()
    let update = try #require(await log.wait { $0.syncGeneration == 2 && isSynced($0) })
    #expect(await controls.connects == 2)
    #expect(update.model.blocks(sessionID: "session:a", me: nil).map(\.id) == ["block:1", "block:2"])
    let second = try #require(await controls.current)
    #expect(second !== first)
    #expect(await second.count("session.list") == 1)

    // Events on the new connection start again at seq 1 and apply without a resync.
    await second.emit(blockEvent("session:a", "block:2", "title_changed", ["title": "after"]))
    _ = try #require(await log.wait { $0.model.block(id: "block:2", me: nil)?.title == "after" })
    #expect(await second.count("session.list") == 1)
    await live.stop()
}

@MainActor
@Test func stopEndsFollowingWithoutReconnecting() async throws {
    let (live, controls, log) = makeLive()
    await live.start()
    _ = try #require(await log.wait(isSynced))
    let control = try #require(await controls.current)
    await live.stop()
    _ = try #require(await log.wait { $0.phase == .idle })
    await control.close()
    try await Task.sleep(for: .milliseconds(100))
    #expect(await controls.connects == 1)
    #expect(log.latest?.phase == .idle)
}

@MainActor
@Test func restartAfterStopReplacesTheSpentConnection() async throws {
    let (live, controls, log) = makeLive()
    await live.start()
    _ = try #require(await log.wait(isSynced))
    let first = try #require(await controls.current)
    await live.stop()
    _ = try #require(await log.wait { $0.phase == .idle })
    #expect(await first.isClosed == false)  // stop() leaves the connection to its other users

    // Its event stream is spent: start() replaces the connection and follows the new one.
    await live.start()
    _ = try #require(await log.wait { $0.syncGeneration == 2 && isSynced($0) })
    #expect(await controls.connects == 2)
    #expect(await first.isClosed)
    let second = try #require(await controls.current)
    #expect(second !== first)
    await second.emit(blockEvent("session:a", "block:1", "title_changed", ["title": "restarted"]))
    _ = try #require(await log.wait { $0.model.block(id: "block:1", me: nil)?.title == "restarted" })
    await live.stop()
}

@MainActor
@Test func aFailedSyncOnALiveConnectionIsRetried() async throws {
    let lists = Counter()
    let (live, controls, log) = makeLive(make: { _ in
        EventControl { method, payload in
            if method == "session.list", lists.next() == 1 { throw ScriptedFailure() }
            return try await liveServer(method, payload)
        }
    })
    await live.start()
    let update = try #require(await log.wait(isSynced))
    #expect(update.syncGeneration == 1)
    #expect(await controls.connects == 1)
    let control = try #require(await controls.current)
    #expect(await control.count("session.list") == 2)
    await live.stop()
}

@MainActor
@Test func aResultFromTheOldConnectionDoesNotTouchTheNewModel() async throws {
    let gate = Gate(closed: true)
    let views = Counter()
    let (live, controls, log) = makeLive(make: { n in
        EventControl { method, payload in
            guard method == "session.view" else { return try await liveServer(method, payload) }
            if n == 1 {
                if views.next() == 1 { return liveView(mainLabel: "main") }
                await gate.wait()  // the refetch hangs until after the reconnect
                return liveView(mainLabel: "old")
            }
            return liveView(mainLabel: "new")
        }
    })
    await live.start()
    _ = try #require(await log.wait(isSynced))
    let first = try #require(await controls.current)
    await first.emit(sessionEvent("session:a", "window_created", ["window_id": "w3"]))
    #expect(await eventually { await first.count("session.view") == 2 })

    await first.close()
    _ = try #require(
        await log.wait {
            $0.syncGeneration == 2 && isSynced($0) && $0.model.block(id: "block:1", me: nil)?.windowLabel == "new"
        })
    await gate.open()
    try await Task.sleep(for: .milliseconds(50))
    let second = try #require(await controls.current)
    await second.emit(blockEvent("session:a", "block:2", "title_changed", ["title": "later"]))
    let update = try #require(await log.wait { $0.model.block(id: "block:2", me: nil)?.title == "later" })
    #expect(update.model.block(id: "block:1", me: nil)?.windowLabel == "new")
    await live.stop()
}

/// Every update the live directory published (that the newest-only buffer let through).
@MainActor
private final class AllUpdates {
    private(set) var all: [LiveDirectoryUpdate] = []

    init(_ live: LiveDirectory) {
        let updates = live.updates
        Task { for await update in updates { self.all.append(update) } }
    }
}

@MainActor
@Test func aBlockBlockedAtConnectShowsWhileSyncingAndTheSyncEndsAfterItsDetails() async throws {
    // block:1 is blocked at connect and answers at once; block:2's status hangs, so the sync is
    // still under way while block:1's status is in.
    let gate = Gate(closed: true)
    let controls = EventControls { _ in
        EventControl { method, payload in
            guard method == "com.superlogical.terminal.program_status" else {
                return try await liveServer(method, payload)
            }
            if payload["block_id"] == "block:1" {
                return ["records": [["state": "blocked", "kind": "question", "msg": "Which one?"]]]
            }
            await gate.wait()
            return ["records": []]
        }
    }
    let live = LiveDirectory(controls: controls, sleep: { _ in }, retryDelays: [.zero])
    let log = AllUpdates(live)
    await live.start()
    // Shown at once (progressively), while the sync is still under way.
    #expect(await eventually { log.all.contains { !$0.model.blockedBlockIDs.isEmpty } })
    try await Task.sleep(for: .milliseconds(50))
    #expect(log.all.allSatisfy { $0.syncGeneration == 0 && $0.phase != .ready && $0.initialSync })

    await gate.open()
    #expect(await eventually { log.all.last.map { $0.syncGeneration == 1 && isSynced($0) } ?? false })
    let beforeDone = log.all.filter { $0.syncGeneration == 0 && !$0.model.blockedBlockIDs.isEmpty }
    #expect(!beforeDone.isEmpty)
    #expect(beforeDone.allSatisfy { $0.phase == .syncing && $0.initialSync })
    let bumped = try #require(log.all.first { $0.syncGeneration == 1 })
    #expect(bumped.phase == .ready)
    #expect(!bumped.initialSync)
    #expect(bumped.model.blockedBlockIDs == ["block:1"])

    // So the app's watcher (quiet during the connection's first sync or with a new generation)
    // adopts it silently.
    var watcher = BlockedWatcher()
    var lastGeneration = 0
    for update in log.all {
        let quiet = update.initialSync || update.syncGeneration != lastGeneration
        lastGeneration = update.syncGeneration
        #expect(watcher.update(blocked: update.model.blockedBlockIDs, quiet: quiet).isEmpty)
    }
    await live.stop()
}

@MainActor
@Test func aSlowStatusDoesNotHoldTheSyncPastTheDeadline() async throws {
    let gate = Gate(closed: true)
    let controls = EventControls { _ in
        EventControl { method, payload in
            if method == "com.superlogical.terminal.program_status", payload["block_id"] == "block:2" {
                await gate.wait()
                return ["records": [["state": "blocked"]]]
            }
            return try await liveServer(method, payload)
        }
    }
    let live = LiveDirectory(
        controls: controls, sleep: { _ in }, retryDelays: [.zero], detailsDeadline: .milliseconds(100))
    let log = UpdateLog(live)
    await live.start()
    let ready = try #require(await log.wait { $0.phase == .ready })
    #expect(ready.syncGeneration == 1)
    #expect(!ready.initialSync)
    #expect(ready.model.block(id: "block:2", me: nil)?.status == nil)

    // It still lands, after the sync: for the app that is news.
    await gate.open()
    let late = try #require(await log.wait { $0.model.blockedBlockIDs == ["block:2"] })
    #expect(late.phase == .ready)
    #expect(!late.initialSync)
    await live.stop()
}

/// `EventControls` whose first connect fails.
private actor FailingFirstConnect: ControlConnecting {
    let inner: EventControls
    private(set) var attempts = 0

    init(_ inner: EventControls) { self.inner = inner }

    func connection() async throws -> ControlConnection {
        attempts += 1
        if attempts == 1 { throw ScriptedFailure() }
        return try await inner.connection()
    }

    func existingControl() async -> (any ControlTransport)? { await inner.existingControl() }
    func disconnect() async { await inner.disconnect() }
    func disconnect(ifCurrent control: any ControlTransport) async { await inner.disconnect(ifCurrent: control) }
}

@MainActor
@Test func retryNowEndsTheBackoffOrSyncsAgain() async throws {
    let sleeper = ManualSleeper()  // the backoff never ends by itself
    let controls = FailingFirstConnect(EventControls { _ in EventControl(liveServer) })
    let live = LiveDirectory(controls: controls, sleep: sleeper.sleep, retryDelays: [.seconds(60)])
    let log = UpdateLog(live)
    await live.start()
    _ = try #require(
        await log.wait {
            if case .failed = $0.phase { return true }
            return false
        })
    #expect(await eventually { sleeper.pending == 1 })

    // Not connected: the connect loop tries again at once.
    await live.retryNow()
    _ = try #require(await log.wait(isSynced))
    #expect(await controls.attempts == 2)

    // Connected: a full sync, waited for.
    let control = try #require(await controls.inner.current)
    #expect(await control.count("session.list") == 1)
    await live.retryNow()
    #expect(await control.count("session.list") == 2)
    #expect(await controls.attempts == 2)
    await live.stop()
}

@MainActor
@Test func networkChangedEndsTheConnectBackoffOnlyWhileNotConnected() async throws {
    let sleeper = ManualSleeper()  // the backoff never ends by itself
    let controls = FailingFirstConnect(EventControls { _ in EventControl(liveServer) })
    let live = LiveDirectory(controls: controls, sleep: sleeper.sleep, retryDelays: [.seconds(60)])
    let log = UpdateLog(live)
    await live.start()
    _ = try #require(
        await log.wait {
            if case .failed = $0.phase { return true }
            return false
        })
    #expect(await eventually { sleeper.pending == 1 })

    // Not connected: the connect loop tries again at once.
    await live.networkChanged()
    _ = try #require(await log.wait(isSynced))
    #expect(await controls.attempts == 2)

    // Connected: nothing is replaced or synced again.
    let control = try #require(await controls.inner.current)
    await live.networkChanged()
    try await Task.sleep(for: .milliseconds(50))
    #expect(await controls.attempts == 2)
    #expect(await control.count("session.list") == 1)
    #expect(await controls.inner.connects == 1)
    await live.stop()
}

@MainActor
@Test func detailsIncludeProcessAndPwd() async throws {
    let (live, _, log) = makeLive()
    await live.start()
    let update = try #require(
        await log.wait { isSynced($0) && $0.model.block(id: "block:1", me: nil)?.pwd != nil })
    let blocks = update.model.blocks(sessionID: "session:a", me: update.clientID)
    #expect(blocks.map(\.program) == [ProgramIdentity(kind: .shell, name: "zsh"), ProgramIdentity(kind: .claude, name: "claude")])
    #expect(blocks.map(\.pwd) == ["/Users/me/1", "/Users/me/2"])
    let windows = update.model.windows(sessionID: "session:a", me: update.clientID)
    #expect(windows.map(\.id) == ["w1", "w2"])
    #expect(windows.map { $0.panes.map(\.id) } == [["block:1"], ["block:2"]])
    await live.stop()
}

@MainActor
@Test func aFailedProcessFetchLeavesTheRestOfTheDetails() async throws {
    let (live, _, log) = makeLive(make: { _ in
        EventControl { method, payload in
            if method == "com.superlogical.terminal.process" || method == "com.superlogical.terminal.pwd" {
                throw ScriptedFailure()
            }
            return try await liveServer(method, payload)
        }
    })
    await live.start()
    let update = try #require(await log.wait(isSynced))
    let block = try #require(update.model.block(id: "block:2", me: nil))
    #expect(block.status?.state == .working)
    #expect(block.pwd == nil)
    #expect(block.program?.kind == .claude)  // from the status app alone
    await live.stop()
}

@MainActor
@Test func processAndPwdEventsRefetch() async throws {
    let processes = Counter()
    let pwds = Counter()
    let (live, controls, log) = makeLive(make: { _ in
        EventControl { method, payload in
            if method == "com.superlogical.terminal.process", payload["block_id"] == "block:1", processes.next() > 1 {
                return ["foreground": ["pid": 7, "name": "nvim", "argv0": "nvim"]]
            }
            if method == "com.superlogical.terminal.pwd", payload["block_id"] == "block:1", pwds.next() > 1 {
                return ["pwd": "file://mac.local/tmp/new%20dir"]
            }
            return try await liveServer(method, payload)
        }
    })
    await live.start()
    _ = try #require(await log.wait { isSynced($0) && $0.model.block(id: "block:1", me: nil)?.program?.name == "zsh" })
    let control = try #require(await controls.current)
    #expect(await control.count("com.superlogical.terminal.process") == 2)
    await control.emit(blockEvent("session:a", "block:1", "process_changed", ["generation": 2, "foreground": ["pid": 7]]))
    let update = try #require(await log.wait { $0.model.block(id: "block:1", me: nil)?.program?.kind == .vim })
    #expect(update.model.block(id: "block:1", me: nil)?.program?.name == "nvim")
    #expect(await control.count("com.superlogical.terminal.process") == 3)

    await control.emit(blockEvent("session:a", "block:1", "pwd_changed", [:]))
    _ = try #require(await log.wait { $0.model.block(id: "block:1", me: nil)?.pwd == "/tmp/new dir" })
    #expect(await control.count("com.superlogical.terminal.pwd") == 3)
    await live.stop()
}
