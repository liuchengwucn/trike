import Foundation
import Testing
import TrikeClient
import TrikeProtocol
import TrikeSession

/// Counts how often the directory connects.
private final class ConnectCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}

private func listingServer(recorder: Recorder) -> FakeControl {
    FakeControl(recorder: recorder) { method, payload in
        switch method {
        case "session.bootstrap":
            return ["client_id": "client:me"]
        case "session.list":
            return ["sessions": [["session_id": "session:a", "label": "work"], ["session_id": "session:b", "label": "misc"]]]
        case "session.list_blocks" where payload["session_id"] == "session:a":
            return [
                "blocks": [
                    ["block_id": "block:1", "label": "shell", "creator_name": "com.superlogical.terminal", "owner": "client:me"],
                    ["block_id": "block:2", "label": "vim", "creator_name": "com.superlogical.terminal", "owner": "client:mac"],
                    ["block_id": "block:3", "label": "web", "creator_name": "com.example.browser"],
                    ["block_id": "block:4", "label": "", "creator_name": "com.superlogical.terminal"],
                ]
            ]
        case "session.list_blocks":
            return ["blocks": []]
        default:
            return [:]
        }
    }
}

/// Lists the sessions over the directory's shared connection (any request would do).
private func listSessions(_ directory: Directory) async throws -> JSONValue {
    try await directory.control().request("session.list", [:])
}

@Test func bootstrapsAndKnowsItsClientID() async throws {
    let recorder = Recorder()
    let control = listingServer(recorder: recorder)
    let directory = Directory { _ in control }
    let list = try await listSessions(directory)
    #expect(list["sessions"]?.arrayValue?.count == 2)
    #expect(recorder.entries.first == "session.bootstrap")
    #expect(await directory.clientID == "client:me")
    #expect(try await directory.connection().clientID == "client:me")
}

@Test func reusesTheConnectionUntilItCloses() async throws {
    let recorder = Recorder()
    let control = listingServer(recorder: recorder)
    let counter = ConnectCounter()
    let directory = Directory { _ in
        counter.increment()
        await control.reopen()
        return control
    }
    _ = try await listSessions(directory)
    _ = try await listSessions(directory)
    #expect(counter.count == 1)

    await control.close()  // the connection failed
    #expect(await directory.existingControl() == nil)
    _ = try await listSessions(directory)
    #expect(counter.count == 2)

    await directory.disconnect()
    #expect(await control.isClosed)
    #expect(await directory.clientID == nil)
}

/// Fails the next `session.list` once with the given error.
private final class FailOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var error: (any Error)?
    func arm(_ error: any Error) { lock.withLock { self.error = error } }
    func take() -> (any Error)? { lock.withLock { defer { error = nil }; return error } }
}

private struct OtherFailure: Error {}

@Test func timedOutRequestDropsTheConnection() async throws {
    let recorder = Recorder()
    let server = listingServer(recorder: Recorder())
    let failure = FailOnce()
    // A silently dead connection: it never reports isClosed, its requests just time out.
    let control = FakeControl(recorder: recorder) { method, payload in
        if method == "session.list", let error = failure.take() { throw error }
        return try await server.request(method, payload)
    }
    let counter = ConnectCounter()
    let directory = Directory { _ in
        counter.increment()
        await control.reopen()
        return control
    }
    _ = try await listSessions(directory)
    #expect(counter.count == 1)

    // Any other error leaves the connection alone.
    failure.arm(OtherFailure())
    await #expect(throws: OtherFailure.self) { try await listSessions(directory) }
    #expect(await directory.existingControl() != nil)
    #expect(!recorder.entries.contains("control.close"))

    // A timeout closes and drops it, both for the caller that got the timeout and for later users.
    let shared = try await directory.control()
    failure.arm(RequestTimedOut(method: "session.list"))
    await #expect(throws: RequestTimedOut.self) { try await listSessions(directory) }
    #expect(recorder.entries.last == "control.close")
    #expect(await control.isClosed)
    #expect(await shared.isClosed)
    #expect(await directory.existingControl() == nil)
    #expect(await directory.clientID == nil)

    // The next use opens a new connection.
    let sessions = try await listSessions(directory)
    #expect(sessions["sessions"]?.arrayValue?.count == 2)
    #expect(counter.count == 2)
    #expect(await directory.clientID == "client:me")
}

@Test func aConnectWaiterDoesNotGetAConnectionClosedByDisconnect() async throws {
    let recorder = Recorder()
    let control = listingServer(recorder: recorder)
    let gate = Gate(closed: true)
    let counter = ConnectCounter()
    let directory = Directory { _ in
        counter.increment()
        await gate.wait()
        await control.reopen()
        return control
    }
    let first = Task { try await directory.control() }
    while counter.count == 0 { try await Task.sleep(for: .milliseconds(1)) }
    let second = Task { try await directory.control() }  // waits on the same connect
    try await Task.sleep(for: .milliseconds(20))
    await directory.disconnect()
    await gate.open()
    await #expect(throws: CancellationError.self) { try await first.value }
    await #expect(throws: CancellationError.self) { try await second.value }
    #expect(await control.isClosed)
    #expect(counter.count == 1)

    // The next caller connects again.
    _ = try await directory.control()
    #expect(counter.count == 2)
}

@Test func disconnectIfCurrentLeavesANewerConnectionAlone() async throws {
    // A session's failed attempt drops its own (dead) connection; a list refresh has already
    // opened a newer one, which must survive.
    let first = listingServer(recorder: Recorder())
    let second = listingServer(recorder: Recorder())
    let counter = ConnectCounter()
    let directory = Directory { _ in
        counter.increment()
        return counter.count == 1 ? first : second
    }
    let old = try await directory.control()
    await first.close()  // it died
    let newer = try await directory.control()  // the refresh reconnects
    #expect(counter.count == 2)

    await directory.disconnect(ifCurrent: old)
    #expect(await second.isClosed == false)
    #expect(try await directory.control() === newer)
    #expect(counter.count == 2)

    // The current one is dropped like disconnect().
    await directory.disconnect(ifCurrent: newer)
    #expect(await second.isClosed)
    #expect(await directory.existingControl() == nil)
}

@Test func disconnectIfCurrentOnAClosedConnectionLeavesTheReconnectAlone() async throws {
    // A session drops the dead connection while a list refresh already waits for the token
    // reconnect: that reconnect must go on, not end in a CancellationError.
    let first = listingServer(recorder: Recorder())
    let second = listingServer(recorder: Recorder())
    let gate = Gate(closed: true)
    let counter = ConnectCounter()
    let directory = Directory { _ in
        counter.increment()
        if counter.count == 1 { return first }
        await gate.wait()
        return second
    }
    let old = try await directory.control()
    await first.close()  // it died without a close frame
    let reconnect = Task { try await directory.control() }
    while counter.count < 2 { try await Task.sleep(for: .milliseconds(1)) }
    await directory.disconnect(ifCurrent: old)
    await gate.open()
    let fresh = try await reconnect.value
    #expect(await second.isClosed == false)
    #expect(try await directory.control() === fresh)
    #expect(counter.count == 2)
}

/// A control connection whose welcome carried `reconnectToken`.
private actor TokenControl: ControlTransport {
    nonisolated let reconnectToken: String?
    private let base: FakeControl

    init(base: FakeControl, token: String) {
        self.base = base
        reconnectToken = token
    }

    func request(_ method: String, _ payload: JSONValue) async throws -> JSONValue {
        try await base.request(method, payload)
    }

    var isClosed: Bool { get async { await base.isClosed } }

    func close() async { await base.close() }
}

@Test func aFailedBootstrapKeepsTheNewWelcomesToken() async throws {
    // The welcome used up the token sent; its new one must be kept even though the bootstrap
    // after it failed.
    let sent = Recorder()
    let counter = ConnectCounter()
    let directory = Directory { token in
        sent.append(token ?? "none")
        counter.increment()
        let number = counter.count
        let base = FakeControl(recorder: Recorder()) { method, _ in
            if method == "session.bootstrap" && number == 2 { throw ScriptedFailure() }
            return ["client_id": "client:me"]
        }
        return TokenControl(base: base, token: "token-\(number)")
    }
    let first = try await directory.control()
    await first.close()  // dropped
    await #expect(throws: ScriptedFailure.self) { try await directory.control() }
    _ = try await directory.control()
    #expect(sent.entries == ["none", "token-1", "token-2"])
}

@Test func disconnectForgetsTheTokenEvenDuringAConnect() async throws {
    let sent = Recorder()
    let gate = Gate(closed: true)
    let counter = ConnectCounter()
    let directory = Directory { token in
        sent.append(token ?? "none")
        counter.increment()
        let number = counter.count
        if number == 2 { await gate.wait() }
        let base = FakeControl(recorder: Recorder()) { _, _ in ["client_id": "client:me"] }
        return TokenControl(base: base, token: "token-\(number)")
    }
    let first = try await directory.control()
    await first.close()
    let reconnect = Task { try await directory.control() }
    while counter.count < 2 { try await Task.sleep(for: .milliseconds(1)) }
    await directory.disconnect()  // on purpose: the next connect is a new client
    await gate.open()
    await #expect(throws: CancellationError.self) { try await reconnect.value }
    _ = try await directory.control()
    #expect(sent.entries == ["none", "token-1", "none"])
}
