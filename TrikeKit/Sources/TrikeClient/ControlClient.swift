import Foundation
import Synchronization
import TrikeProtocol

/// The control connection (`/api/control`, subprotocol `rex.control.v1`).
public actor ControlClient {
    public static let subprotocol = "rex.control.v1"
    public static let requestedRevision = 31
    /// The oldest revision this client works with; the server refuses the hello below it.
    public static let minimumRevision = 31
    public static let terminalTickets: JSONValue = [
        [
            "creator_name": "com.superlogical.terminal",
            "data_ref_id": "terminal",
            "subprotocol": .string(DataHandshake.subprotocolTerminal),
        ]
    ]

    public nonisolated let welcome: JSONValue
    public nonisolated let apiRevision: Int
    /// This client's ID (`welcome.client.id`); the same after a resumed reconnect.
    public nonisolated var clientID: String? { welcome["client"]?["id"]?.stringValue }
    /// The token to continue this client on a new connection. A secret: never log it.
    public nonisolated var reconnectToken: String? { welcome["client"]?["reconnect_token"]?.stringValue }
    /// This connection continued an existing client (the hello's token was accepted).
    public nonisolated var resumed: Bool { welcome["client"]?["resumed"]?.boolValue ?? false }
    public nonisolated let events: AsyncStream<JSONValue>
    /// The welcome's `limits.max_message_bytes`: `call` refuses a larger request. nil = no limit.
    public nonisolated let maxMessageBytes: Int?

    private let socket: WebSocket
    /// Prefixes this connection's log lines (the app's host tag); may be empty.
    private let logTag: String
    private let eventSink: AsyncStream<JSONValue>.Continuation
    private var pending: [String: AsyncThrowingStream<JSONValue, Error>.Continuation] = [:]
    private var nextID = 1
    private var closedError: Error?
    private var reader: Task<Void, Never>?
    private var pinger: Task<Void, Never>?
    /// When the last message (or pong) came from the server: proof that the connection is alive.
    private var lastHeard = ContinuousClock.now
    /// The round trip of the keepalive's latest answered ping (nil until one is answered). Pings go
    /// out only after a quiet spell, so on a busy connection this can be old or missing.
    public private(set) var lastRoundTrip: Duration?

    private init(socket: WebSocket, welcome: JSONValue, logTag: String) {
        self.socket = socket
        self.logTag = logTag
        self.welcome = welcome
        apiRevision = welcome["api_revision"]?.intValue ?? 0
        maxMessageBytes = welcome["limits"]?["max_message_bytes"]?.intValue
        (events, eventSink) = AsyncStream.makeStream(of: JSONValue.self, bufferingPolicy: .bufferingNewest(1000))
    }

    /// Opens the control connection: hello, then the server's welcome.
    ///
    /// `kind`, `name`, `platform` and `version` go into the hello's `client` object (the app passes
    /// `kind: "app"`). The whole handshake (DNS, TLS, WebSocket upgrade, welcome) must finish within
    /// `timeout`, else the socket is closed and `RequestTimedOut(method: "control handshake")` is
    /// thrown. Cancelling the calling task closes the socket at once and throws `CancellationError`.
    /// Once the welcome has been accepted, neither the timer nor a cancellation touches the socket.
    ///
    /// `reconnectToken` (the last welcome's `client.reconnect_token`, sent within 60 s of a drop
    /// without a close frame) asks the server to continue that client; check `resumed` on the result.
    ///
    /// Once connected, the client pings the server after 5 s without a message; if nothing comes
    /// back within 5 s the connection is ended without a close frame (`isClosed`, pending calls
    /// fail with `ConnectionClosed`), so the server keeps the client for a reconnect-token continue.
    ///
    /// The connection goes through `endpoint.proxy` (SOCKS5) if one is set.
    ///
    /// The connect, its result and the connection's end go to `TrikeLog` (category `control`),
    /// each line prefixed with `logTag` (the app's tag for the host; never its name or address).
    public static func connect(
        to endpoint: ServerEndpoint, kind: String = "cli", name: String = "trike-cli", platform: String = "macos",
        version: String = "0.1.0", timeout: Duration = .seconds(15), reconnectToken: String? = nil,
        logTag: String = ""
    ) async throws -> ControlClient {
        try await connect(
            to: endpoint, kind: kind, name: name, platform: platform, version: version, timeout: timeout,
            reconnectToken: reconnectToken, keepalive: .standard, logTag: logTag)
    }

    /// `connect` with the keepalive timing given (tests); nil turns it off.
    static func connect(
        to endpoint: ServerEndpoint, kind: String = "cli", name: String = "trike-cli", platform: String = "macos",
        version: String = "0.1.0", timeout: Duration = .seconds(15),
        reconnectToken: String? = nil, keepalive: Keepalive?, logTag: String = ""
    ) async throws -> ControlClient {
        let route = endpoint.proxy == nil ? "direct" : "via proxy"
        TrikeLog.log(
            "control", tagged(logTag, "connecting (\(route), \(reconnectToken == nil ? "new client" : "with token"))"))
        do {
            let client = try await open(
                to: endpoint, kind: kind, name: name, platform: platform, version: version, timeout: timeout,
                reconnectToken: reconnectToken, keepalive: keepalive, logTag: logTag)
            let resumed = reconnectToken == nil ? "" : client.resumed ? ", client continued" : ", new client"
            TrikeLog.log("control", tagged(logTag, "connected, revision \(client.apiRevision)\(resumed)"))
            return client
        } catch {
            TrikeLog.log("control", tagged(logTag, "connect failed: \(TrikeLog.describe(error))"))
            throw error
        }
    }

    /// "<tag> message", or the message alone without a tag.
    static func tagged(_ tag: String, _ message: String) -> String {
        tag.isEmpty ? message : "\(tag) \(message)"
    }

    private static func open(
        to endpoint: ServerEndpoint, kind: String, name: String, platform: String, version: String,
        timeout: Duration, reconnectToken: String?, keepalive: Keepalive?, logTag: String
    ) async throws -> ControlClient {
        let hello = Self.hello(
            kind: kind, name: name, platform: platform, version: version, reconnectToken: reconnectToken)
        let helloText = hello.compactJSON
        guard helloText.utf8.count < maxHelloBytes else {
            throw ProtocolViolation("hello is \(helloText.utf8.count) bytes, must be under \(maxHelloBytes)")
        }

        let socket = try WebSocket(url: endpoint.url("/api/control"), subprotocol: subprotocol, proxy: endpoint.proxy)
        // The handshake, the timer and a cancellation race to claim the outcome; only the winner acts.
        // The timer and the cancellation close the socket, which fails the send/receive the handshake
        // is waiting on; a handshake that finished first keeps its socket.
        let outcome = HandshakeOutcome()
        let timer = Task {
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            if outcome.claim(.timedOut) { socket.close(.goingAway) }
        }
        defer { timer.cancel() }
        let welcome: JSONValue
        do {
            welcome = try await withTaskCancellationHandler {
                try await handshake(on: socket, hello: helloText)
            } onCancel: {
                if outcome.claim(.cancelled) { socket.close(.goingAway) }
            }
            timer.cancel()
            guard outcome.claim(.done) else {
                // The timer or a cancellation closed the socket just as the welcome arrived.
                throw ConnectionClosed(code: 0, reason: nil, underlying: "control handshake aborted")
            }
        } catch {
            socket.close(error is ProtocolViolation ? .protocolError : .goingAway)
            switch outcome.value {
            case .timedOut: throw RequestTimedOut(method: "control handshake")
            case .cancelled: throw CancellationError()
            case .pending, .done: throw error
            }
        }
        let client = ControlClient(socket: socket, welcome: welcome, logTag: logTag)
        await client.startReading()
        if let keepalive { await client.startKeepalive(keepalive) }
        return client
    }

    /// The hello. `reconnectToken` (from the last welcome) asks the server to continue that client;
    /// it is a secret: never log the result.
    static func hello(kind: String, name: String, platform: String, version: String, reconnectToken: String?)
        -> JSONValue
    {
        var hello: [String: JSONValue] = [
            "type": "hello",
            "api_revision": .int(requestedRevision),
            "api_min_revision": .int(minimumRevision),
            "client": [
                "kind": .string(kind), "platform": .string(platform), "name": .string(name),
                "version": .string(version),
            ],
        ]
        if let reconnectToken { hello["reconnect_token"] = .string(reconnectToken) }
        return .object(hello)
    }

    private static func handshake(on socket: WebSocket, hello: String) async throws -> JSONValue {
        try await socket.send(text: hello)
        guard case .string(let text) = try await socket.receive() else {
            throw ProtocolViolation("first control message was not text")
        }
        // Never embed the welcome text in errors: it carries client.reconnect_token.
        guard let parsed = try? JSONValue.parse(Data(text.utf8)) else {
            throw ProtocolViolation("first control message is not valid JSON")
        }
        let type = parsed["type"]?.stringValue
        let proto = parsed["protocol"]?.stringValue
        guard type == "welcome", proto == subprotocol else {
            throw ProtocolViolation(
                "unexpected first control message: type=\(type ?? "nil") protocol=\(proto ?? "nil")")
        }
        guard socket.negotiatedSubprotocol == subprotocol else {
            throw ProtocolViolation(
                "server did not accept subprotocol \(subprotocol) (got \(socket.negotiatedSubprotocol ?? "none"))")
        }
        return parsed
    }

    /// The connection has failed or `close()` was called; every later `call` throws.
    public var isClosed: Bool { closedError != nil }

    /// A received message for a recording's log: its type, the event's or response's name and
    /// its size; never its content.
    static func received(_ message: JSONValue, bytes: Int) -> String {
        switch message["type"]?.stringValue {
        case "response":
            return "received response \(message["id"]?.stringValue ?? "?"), \(bytes) bytes"
        case "event":
            // Protocol names only: session_event → its event's type → a block event's name.
            let payload = message["payload"]
            let event = payload?["payload"]?["event"]
            let eventType = event?["type"]?.stringValue
            let blockEvent = eventType == "block_event" ? event?["payload"]?["name"]?.stringValue : nil
            let names = [payload?["type"]?.stringValue, eventType, blockEvent]
                .compactMap { $0 }.filter { name in name.allSatisfy { $0.isLetter || $0 == "_" } }
            return "received event \(names.joined(separator: "/")), \(bytes) bytes"
        default:
            return "received a message of another type, \(bytes) bytes"
        }
    }

    /// The server rejects a hello of 512 bytes or more.
    static let maxHelloBytes = 512

    private func startReading() {
        reader = Task { await self.readLoop() }
    }

    /// While the connection is open: once no message has arrived for `interval`, a ping; if
    /// neither its pong nor any message comes within `timeout`, the connection is ended. A dead
    /// connection is noticed within `interval + timeout` of the last message.
    private func startKeepalive(_ keepalive: Keepalive) {
        let socket = self.socket
        lastHeard = .now
        pinger = Task { [weak self] in
            while true {
                guard let due = await self?.lastHeard.advanced(by: keepalive.interval) else { return }
                if ContinuousClock.now < due {
                    try? await Task.sleep(until: due, clock: .continuous)
                    if Task.isCancelled { return }
                    continue  // something may have arrived meanwhile
                }
                guard let self, !(await self.isClosed) else { return }
                let sent = ContinuousClock.now
                if await socket.ping(timeout: keepalive.timeout) {
                    await self.heard(roundTrip: ContinuousClock.now - sent)
                    continue
                }
                if await self.lastHeard >= sent { continue }  // a message came instead
                await self.keepaliveFailed(keepalive.timeout)
                return
            }
        }
    }

    /// How long `measureRoundTrip()` waits for its pong.
    public static let measureTimeout: Duration = .seconds(5)

    /// One WebSocket ping now (besides the keepalive's): its round trip, also kept as
    /// `lastRoundTrip`; nil if no pong came within `measureTimeout` or the connection is closed. A
    /// missed pong here does not end the connection (that is the keepalive's call). No parameters,
    /// so it satisfies `ControlTransport.measureRoundTrip()`.
    public func measureRoundTrip() async -> Duration? {
        guard closedError == nil else { return nil }
        let sent = ContinuousClock.now
        guard await socket.ping(timeout: Self.measureTimeout) else { return nil }
        let roundTrip = ContinuousClock.now - sent
        heard(roundTrip: roundTrip)
        return roundTrip
    }

    private func heard(roundTrip: Duration? = nil) {
        lastHeard = .now
        if let roundTrip { lastRoundTrip = roundTrip }
    }

    /// No pong: the connection is dead (or as good as). Fails every waiting call at once rather
    /// than when the read loop notices the socket close.
    private func keepaliveFailed(_ timeout: Duration) {
        guard closedError == nil else { return }
        let error = ConnectionClosed(code: 0, reason: nil, underlying: "no pong within \(timeout)")
        closedError = error
        TrikeLog.log("control", Self.tagged(logTag, "keepalive: no pong within \(timeout), dropping the connection"))
        for waiter in pending.values { waiter.finish(throwing: error) }
        pending.removeAll()
        // No close frame: the server takes this as a network drop and keeps the client for 60 s,
        // so the next connect can continue it with the reconnect token (`resumed == true`).
        socket.abort()
    }

    private func readLoop() async {
        do {
            while true {
                guard case .string(let text) = try await socket.receive() else {
                    throw ProtocolViolation("binary message on the control connection")
                }
                lastHeard = .now
                guard let message = try? JSONValue.parse(Data(text.utf8)) else {
                    throw ProtocolViolation("control message is not valid JSON")
                }
                TrikeLog.detail("control", Self.tagged(self.logTag, Self.received(message, bytes: text.utf8.count)))
                switch message["type"]?.stringValue {
                case "response":
                    if let id = message["id"]?.stringValue, let waiter = pending.removeValue(forKey: id) {
                        waiter.yield(message)
                        waiter.finish()
                    }
                case "event":
                    eventSink.yield(message)
                default:
                    break  // unknown message types are skipped, as the protocol requires
                }
            }
        } catch {
            // A protocol violation leaves the WebSocket open; close it so the server sees it promptly.
            // For a transport failure the socket is already dead and this is a no-op.
            socket.close(error is ProtocolViolation ? .protocolError : .goingAway)
            if closedError == nil {
                closedError = error  // keep close()'s "closed by the client"
                TrikeLog.log("control", Self.tagged(logTag, "connection ended: \(TrikeLog.describe(error))"))
            }
            pinger?.cancel()
            for waiter in pending.values { waiter.finish(throwing: error) }
            pending.removeAll()
            eventSink.finish()
        }
    }

    public func call(_ method: String, _ payload: JSONValue? = nil, timeout: Duration = .seconds(15)) async throws
        -> JSONValue
    {
        try await callWithSeq(method, payload, timeout: timeout).payload
    }

    /// `call`, plus the response's `seq`: the seq of the last event the server had queued for this
    /// connection when it started the request (0 if none). Events with a seq at or below it are
    /// already reflected in the result.
    public func callWithSeq(_ method: String, _ payload: JSONValue? = nil, timeout: Duration = .seconds(15))
        async throws -> (payload: JSONValue, seq: Int)
    {
        if let closedError { throw closedError }
        let id = String(nextID)
        nextID += 1
        var request: [String: JSONValue] = ["type": "request", "id": .string(id), "method": .string(method)]
        if let payload { request["payload"] = payload }
        let text = JSONValue.object(request).compactJSON
        try Self.checkSize(Data(text.utf8), limit: maxMessageBytes, method: method)
        TrikeLog.detail("control", Self.tagged(logTag, "sent \(method), \(text.utf8.count) bytes"))

        // Register before sending: the response may arrive while send() is suspended.
        let (responses, waiter) = AsyncThrowingStream.makeStream(of: JSONValue.self)
        pending[id] = waiter
        let timer = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            await self?.expire(id, method: method)
        }
        // Runs on the actor on every exit path, including cancellation. Response, timeout and read-loop
        // failure already removed the entry; finishing an already-finished stream is a no-op.
        defer {
            timer.cancel()
            pending.removeValue(forKey: id)?.finish()
        }

        do {
            try await socket.send(text: text)
        } catch {
            try Task.checkCancellation()
            throw error
        }
        // Cancelling this task ends the stream iteration with nil.
        for try await response in responses {
            if let error = response["error"], error != .null { throw RexError(method: method, error: error) }
            return (response["payload"] ?? .null, response["seq"]?.intValue ?? 0)
        }
        try Task.checkCancellation()
        throw closedError ?? ConnectionClosed(code: 0, reason: nil, underlying: "no response to \(method)")
    }

    /// Throws `MessageTooLarge` if `data` (a request's UTF-8 text) exceeds the server's `limit`.
    static func checkSize(_ data: Data, limit: Int?, method: String) throws {
        if let limit, data.count > limit { throw MessageTooLarge(method: method, bytes: data.count, limit: limit) }
    }

    private func expire(_ id: String, method: String) {
        pending.removeValue(forKey: id)?.finish(throwing: RequestTimedOut(method: method))
    }

    public func blockCall(sessionID: String, blockID: String, method: String, args: JSONValue = [:]) async throws
        -> JSONValue
    {
        try await call(method, ["session_id": .string(sessionID), "block_id": .string(blockID), "args": args])
    }

    /// First request on the connection: attach one session and get terminal data tickets.
    public func bootstrap(sessionID: String) async throws -> JSONValue {
        let boot = try await call(
            "session.bootstrap",
            [
                "event_scope": "session",
                "attach_session_ids": [.string(sessionID)],
                "data_tickets": Self.terminalTickets,
            ])
        guard let attached = boot["attached_sessions"]?.arrayValue, !attached.isEmpty else {
            throw RexError(method: "session.bootstrap", error: ["code": "session_not_found", "message": .string(sessionID)])
        }
        return boot
    }

    public func newTicket(sessionID: String, blockID: String) async throws -> String {
        let result = try await call(
            "data.connect",
            [
                "session_id": .string(sessionID),
                "block_id": .string(blockID),
                "data_ref_id": "terminal",
                "subprotocol": .string(DataHandshake.subprotocolTerminal),
            ])
        guard let ticket = result["ticket"]?.stringValue else { throw ProtocolViolation("data.connect returned no ticket") }
        return ticket
    }

    public static func ticket(in bootstrap: JSONValue, blockID: String) -> String? {
        for entry in bootstrap["data_tickets"]?.arrayValue ?? [] where entry["block_id"]?.stringValue == blockID {
            return entry["ticket"]?.stringValue
        }
        return nil
    }

    public func close() async {
        if closedError == nil {
            closedError = ConnectionClosed(code: 1000, reason: nil, underlying: "closed by the client")
            TrikeLog.log("control", Self.tagged(logTag, "closed by the app"))
        }
        pinger?.cancel()
        socket.close(.normalClosure)
        await reader?.value
    }
}

/// How a control handshake ended: claimed once, by whichever of the handshake, its timer or a
/// cancellation gets there first.
final class HandshakeOutcome: Sendable {
    enum Value: Sendable { case pending, done, timedOut, cancelled }
    private let state = Mutex(Value.pending)
    /// Sets the outcome if it is still pending; returns whether this call set it.
    func claim(_ new: Value) -> Bool {
        state.withLock {
            guard $0 == .pending else { return false }
            $0 = new
            return true
        }
    }
    var value: Value { state.withLock { $0 } }
}

/// Every block in a session view (windows -> layers -> blocks), each once, in order.
public func blocks(inView view: JSONValue) -> [JSONValue] {
    var seen = Set<String>()
    var out: [JSONValue] = []
    for window in view["windows"]?.arrayValue ?? [] {
        for layer in window["layers"]?.arrayValue ?? [] {
            for block in layer["blocks"]?.arrayValue ?? [] {
                guard let id = block["block_id"]?.stringValue, seen.insert(id).inserted else { continue }
                out.append(block)
            }
        }
    }
    return out
}
