import TrikeClient
import TrikeProtocol

/// The control-connection calls TrikeSession makes. `ControlClient` conforms; tests use fakes.
public protocol ControlTransport: AnyObject, Sendable {
    /// One request; returns the response payload, throws `RexError` when the server answered with
    /// an error and `RequestTimedOut` / `ConnectionClosed` when the connection failed.
    func request(_ method: String, _ payload: JSONValue) async throws -> JSONValue
    /// The connection failed or was closed; every later request throws.
    var isClosed: Bool { get async }
    func close() async
    /// `request`, plus the response's `seq` (see `ControlClient.callWithSeq`); 0 if unknown.
    func requestWithSeq(_ method: String, _ payload: JSONValue) async throws -> (payload: JSONValue, seq: Int)
    /// The connection's events (`{"type":"event",…}` messages); nil if it has none. One consumer only.
    var eventStream: AsyncStream<JSONValue>? { get }
    /// The token to continue this client after a drop (a secret); nil if the server gave none.
    var reconnectToken: String? { get }
    /// The round trip of the latest keepalive ping (`ControlClient.lastRoundTrip`); nil if unknown.
    var lastRoundTrip: Duration? { get async }
    /// One ping now (`ControlClient.measureRoundTrip`); nil if unanswered or unsupported.
    func measureRoundTrip() async -> Duration?
}

extension ControlTransport {
    public func requestWithSeq(_ method: String, _ payload: JSONValue) async throws -> (payload: JSONValue, seq: Int) {
        (try await request(method, payload), 0)
    }
    public var eventStream: AsyncStream<JSONValue>? { nil }
    public var reconnectToken: String? { nil }
    public var lastRoundTrip: Duration? { nil }
    public func measureRoundTrip() async -> Duration? { nil }

    /// A block method: `{session_id, block_id, args}`.
    public func blockRequest(sessionID: String, blockID: String, method: String, args: JSONValue = [:])
        async throws -> JSONValue
    {
        try await request(method, ["session_id": .string(sessionID), "block_id": .string(blockID), "args": args])
    }
}

extension ControlClient: ControlTransport {
    /// Keystrokes time out after 8 s instead of 15: a write that hangs means a dead connection,
    /// and the user is waiting on it. Everything else keeps `call`'s default.
    static let writeTimeout: Duration = .seconds(8)

    public func request(_ method: String, _ payload: JSONValue) async throws -> JSONValue {
        if method == "com.superlogical.terminal.write" {
            return try await call(method, payload, timeout: Self.writeTimeout)
        }
        return try await call(method, payload)
    }

    public func requestWithSeq(_ method: String, _ payload: JSONValue) async throws -> (payload: JSONValue, seq: Int) {
        try await callWithSeq(method, payload)
    }

    public nonisolated var eventStream: AsyncStream<JSONValue>? { events }
}

/// A control connection together with its client ID, read from the same connect so the two always
/// belong together.
public struct ControlConnection: Sendable {
    public let transport: any ControlTransport
    /// The connection's client ID (from `session.bootstrap`); nil if the server sent none.
    public let clientID: String?

    public init(transport: any ControlTransport, clientID: String?) {
        self.transport = transport
        self.clientID = clientID
    }
}

/// The app's one shared control connection (`Directory` implements it).
public protocol ControlConnecting: Sendable {
    /// The connected, bootstrapped control connection and its client ID; opens one if there is
    /// none or it has failed.
    func connection() async throws -> ControlConnection
    /// The current connection if it is still up; never opens one.
    func existingControl() async -> (any ControlTransport)?
    /// An intentional leave: closes the connection (with a close frame, which ends the client on
    /// the server at once) and forgets the reconnect token, so the next `connection()` opens a new
    /// client.
    func disconnect() async
    /// A connection that broke: closes `control` (a connection this connector handed out) and, if
    /// it is still the current one, drops it, but keeps the reconnect token, so the next
    /// `connection()` tries to continue the client. That only works if the server did not see a
    /// close frame: closing a connection that is still open sends one and ends the client (the
    /// next connect then comes back as a new client). A current connection that is already closed
    /// is only forgotten, leaving a connect under way alone. A newer connection opened meanwhile
    /// is left alone.
    func disconnect(ifCurrent control: any ControlTransport) async
}

extension ControlConnecting {
    /// `connection()` without the client ID.
    public func control() async throws -> any ControlTransport {
        try await connection().transport
    }
}

/// One terminal data stream (everything after WELCOME).
public protocol DataStream: Sendable {
    /// The WELCOME's channel nonce, for `TerminalStreamParser`.
    var nonce: UInt64 { get }
    /// The next chunk, or nil once the connection has closed.
    func receive() async throws -> [UInt8]?
    /// Closes with 1000, which ends the stream on the server; `receive()` then returns nil.
    func close() async
    /// The close code once the connection has ended (4000 = block closed, 0 = it failed without a
    /// close frame); nil while it is open.
    func closeCode() async -> Int?
    /// Ends this connection with 1001 so the stream waits on the server for a RESUME; `receive()`
    /// still hands out what was already on its way, then returns nil.
    func drop() async
    /// Continues the stream on a new connection (RESUME, exact byte count). After it returns,
    /// `receive()` goes on with the next unread byte, same nonce. Throws `DataRejected` if refused.
    /// Call it only after `receive()` has returned nil.
    func resume() async throws
}

/// Opens data streams. Throws `DataRejected` on REJECT.
public protocol DataConnecting: Sendable {
    func open(ticket: String) async throws -> any DataStream
}

/// `DataConnecting` over `DataClient`.
public struct LiveDataConnector: DataConnecting {
    private let resolve: @Sendable () async throws -> ServerEndpoint

    public init(endpoint: ServerEndpoint) {
        self.resolve = { endpoint }
    }

    /// Asks `resolve` for the endpoint on every `open`: the tailnet proxy port can change between
    /// connects.
    public init(resolve: @escaping @Sendable () async throws -> ServerEndpoint) {
        self.resolve = resolve
    }

    public func open(ticket: String) async throws -> any DataStream {
        let client = DataClient(endpoint: try await resolve())
        let welcome = try await client.open(ticket: ticket)
        return LiveDataStream(client: client, nonce: welcome.nonce)
    }
}

struct LiveDataStream: DataStream {
    let client: DataClient
    let nonce: UInt64

    func receive() async throws -> [UInt8]? { try await client.receive() }
    func close() async { await client.close() }
    func closeCode() async -> Int? { await client.lastClose?.code }
    func drop() async { await client.drop() }
    func resume() async throws { _ = try await client.resume() }
}
