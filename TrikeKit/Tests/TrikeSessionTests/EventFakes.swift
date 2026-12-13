import Foundation
import TrikeClient
import TrikeProtocol
@testable import TrikeSession

/// A control connection with scripted answers, a seq counter shared by events and responses (as on
/// the server), and events the test emits by hand.
actor EventControl: ControlTransport {
    nonisolated let eventStream: AsyncStream<JSONValue>?
    private let sink: AsyncStream<JSONValue>.Continuation
    private var seq = 0
    private var closed = false
    private var handler: @Sendable (String, JSONValue) async throws -> JSONValue
    private(set) var calls: [String] = []

    init(_ handler: @escaping @Sendable (String, JSONValue) async throws -> JSONValue) {
        let (stream, sink) = AsyncStream.makeStream(of: JSONValue.self)
        eventStream = stream
        self.sink = sink
        self.handler = handler
    }

    func setHandler(_ handler: @escaping @Sendable (String, JSONValue) async throws -> JSONValue) {
        self.handler = handler
    }

    func request(_ method: String, _ payload: JSONValue) async throws -> JSONValue {
        try await requestWithSeq(method, payload).payload
    }

    func requestWithSeq(_ method: String, _ payload: JSONValue) async throws -> (payload: JSONValue, seq: Int) {
        if closed { throw ConnectionClosed(code: 0, reason: nil, underlying: "closed") }
        calls.append(method)
        let seqAtStart = seq
        return (try await handler(method, payload), seqAtStart)
    }

    /// How many requests for `method` were made.
    func count(_ method: String) -> Int { calls.filter { $0 == method }.count }

    /// Emits an event (`payload` is the event body: `{"type":…,"payload":…}`).
    func emit(_ payload: JSONValue) {
        seq += 1
        sink.yield(["type": "event", "seq": .int(seq), "payload": payload])
    }

    /// Emits a raw message (to fake a seq gap).
    func emitRaw(_ message: JSONValue) { sink.yield(message) }

    var isClosed: Bool { closed }

    func close() {
        closed = true
        sink.finish()
    }
}

/// `ControlConnecting` handing out `EventControl`s: the same one until it closes, then a new one.
actor EventControls: ControlConnecting {
    private let make: @Sendable (Int) -> EventControl
    private(set) var current: EventControl?
    private(set) var all: [EventControl] = []
    private(set) var connects = 0

    /// `make` gets the connection's number (1-based).
    init(_ make: @escaping @Sendable (Int) -> EventControl) {
        self.make = make
    }

    func connection() async throws -> ControlConnection {
        if let current, !(await current.isClosed) {
            return ControlConnection(transport: current, clientID: "client:me")
        }
        connects += 1
        let control = make(connects)
        current = control
        all.append(control)
        return ControlConnection(transport: control, clientID: "client:me")
    }

    func existingControl() async -> (any ControlTransport)? {
        guard let current, !(await current.isClosed) else { return nil }
        return current
    }

    func disconnect() async {
        let old = current
        current = nil
        await old?.close()
    }

    func disconnect(ifCurrent control: any ControlTransport) async {
        if let current, current === control { self.current = nil }
        await control.close()
    }
}

func sessionEvent(_ sessionID: String, _ type: String, _ payload: JSONValue) -> JSONValue {
    [
        "type": "session_event",
        "payload": ["session_id": .string(sessionID), "event": ["type": .string(type), "payload": payload]],
    ]
}

func blockEvent(_ sessionID: String, _ blockID: String, _ name: String, _ payload: JSONValue) -> JSONValue {
    sessionEvent(
        sessionID, "block_event",
        [
            "block_id": .string(blockID), "creator_name": "com.superlogical.terminal", "name": .string(name),
            "payload": payload,
        ])
}
