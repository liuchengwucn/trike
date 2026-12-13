import Foundation
import Network
import Synchronization
import TrikeClient
import TrikeProtocol

/// Forwards connections from a local listener on the phone to host:port on the block's machine
/// through a com.superlogical.tunnel.dial block that this client owns.
///
/// The listener binds 127.0.0.1 only (`requiredLocalEndpoint`), so nothing else on the network can
/// reach it. Each accepted TCP connection gets its own rex.data.bytes.v1 stream (`data.connect` with a
/// fresh `conn:<uuid>` ref) and bytes are pumped both ways, one message (at most 64 KiB) in flight
/// per direction: the local socket is read only after the stream took the previous chunk, and the
/// stream's bounded inbox is drained only as fast as the local socket takes it.
///
/// A local EOF ends our direction (an empty message); the peer's empty message half-closes the
/// local socket. Close code 1000 ends a connection normally; any other code (1001 "data provider
/// canceled": nothing listens on the target port) resets it.
///
/// The block belongs to the client that created it, and only the owner opens streams. A control
/// connection that was replaced by a new client (its token could not continue the old one) has
/// lost the block: the tunnel attaches again and makes a new block (once per connection attempt)
/// when `data.connect` fails or the client ID changed.
public actor Tunnel {
    public nonisolated let sessionID: String
    public nonisolated let targetPort: Int
    /// What the tunnel dials on the block's machine (`127.0.0.1`, or `::1` for an IPv6-only server).
    public nonisolated let targetHost: String
    private let controls: any ControlConnecting
    private let endpoint: @Sendable () async throws -> ServerEndpoint
    private let makeStream: BytesStreamFactory
    private let requestedLocalPort: Int
    private let closeTimeout: Duration

    public static let dialFlavor = "com.superlogical.tunnel.dial"
    /// The tunnel block's label: this prefix and the target port.
    public static let labelPrefix = "trike-forward-"
    /// The most local connections relayed at once; more are refused (a browser opens about six).
    public static let maxConnections = 64
    /// How long a connection whose both directions ended waits for the server's close.
    static let standardCloseTimeout: Duration = .seconds(10)

    public enum State: Sendable, Equatable {
        case idle, running, stopped
    }

    public private(set) var state: State = .idle
    /// The local port (127.0.0.1) once started.
    public private(set) var localPort: Int?
    /// The tunnel block, while there is one.
    public private(set) var blockID: String?
    /// The client that created `blockID` (its owner), if the server said.
    private var blockOwner: String?
    /// A block whose stream Rex refused (`refusalCodes`): the next connection makes a new one.
    private var refusedBlock: String?
    /// When the block was made again lately (the budget, `spendRecreation`).
    private var recreations: [ContinuousClock.Instant] = []
    /// The control connection last attached to the session.
    private var attached: (any ControlTransport)?
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "trike.tunnel")

    private struct Connection {
        let task: Task<Void, Never>
        let local: LocalSocket
        var stream: (any BytesStream)?
    }

    private var connections: [Int: Connection] = [:]
    private var nextConnection = 0
    /// Connections accepted so far (for the log).
    private var accepted = 0
    /// When the last connection ended (or the tunnel started); nil while any is open.
    private var idleSince: ContinuousClock.Instant?

    /// Serializes attaching and (re)creating the block between concurrent connections.
    private var preparing = false
    private var preparingWaiters: [CheckedContinuation<Void, Never>] = []

    /// `endpoint` is asked for on every stream (the tailnet proxy port can change). `localPort` 0
    /// picks a free port; `targetHost` is what the block dials (`127.0.0.1` by default).
    public init(
        sessionID: String, targetPort: Int, controls: any ControlConnecting,
        endpoint: @escaping @Sendable () async throws -> ServerEndpoint,
        localPort: Int = 0, targetHost: String = "127.0.0.1"
    ) {
        self.init(
            sessionID: sessionID, targetPort: targetPort, controls: controls, endpoint: endpoint,
            localPort: localPort, targetHost: targetHost, makeStream: nil, closeTimeout: nil)
    }

    /// `init` with the streams and the close wait given (tests).
    init(
        sessionID: String, targetPort: Int, controls: any ControlConnecting,
        endpoint: @escaping @Sendable () async throws -> ServerEndpoint,
        localPort: Int, targetHost: String, makeStream: BytesStreamFactory?, closeTimeout: Duration?
    ) {
        self.sessionID = sessionID
        self.targetPort = targetPort
        self.targetHost = targetHost
        self.controls = controls
        self.endpoint = endpoint
        self.requestedLocalPort = localPort
        self.makeStream = makeStream ?? { BytesClient(endpoint: $0) }
        self.closeTimeout = closeTimeout ?? Self.standardCloseTimeout
    }

    private func trace(_ message: String) {
        TrikeLog.log("forward", "port \(targetPort): \(message)")
    }

    // MARK: start and stop

    /// Starts listening on 127.0.0.1 and creates the tunnel block; returns the local port. Throws
    /// if the port cannot be bound or the block cannot be made (the listener is closed again).
    /// Call it once.
    public func start() async throws -> Int {
        guard state == .idle else {
            if let localPort, state == .running { return localPort }
            throw CancellationError()
        }
        state = .running
        let port: Int
        do {
            port = try await listen()
            localPort = port
            let (control, _) = try await ready(replacing: nil)
            await sweepOrphans(on: control)
        } catch {
            trace("start failed: \(TrikeLog.describe(error))")
            listener?.cancel()
            listener = nil
            if state == .running { state = .stopped }
            if let blockID { await closeBlock(blockID) }
            throw error
        }
        guard state == .running else { throw CancellationError() }  // stopped meanwhile
        idleSince = .now
        trace("listening on local port \(port), block \(TrikeLog.short(blockID ?? ""))")
        return port
    }

    /// Stops listening, ends every connection (the local sockets are reset) and closes the tunnel
    /// block (best-effort, on the current control connection only: never connects for it).
    public func stop() async {
        guard state != .stopped else { return }
        state = .stopped
        listener?.cancel()
        listener = nil
        let open = connections
        for connection in open.values {
            connection.stream?.cancel()
            connection.local.reset()
            connection.task.cancel()
        }
        // The connections end at once (their sockets are reset); a block being made (a start or a
        // re-make in flight) is closed by its maker once it sees the stop. Neither may hold the
        // caller (the app's teardown) for long.
        let tasks = open.values.map(\.task)
        await Self.wait(atMost: Self.stopWait) {
            for task in tasks { await task.value }
            await self.drainPreparing()
        }
        connections = [:]
        if let blockID {
            self.blockID = nil
            await closeBlock(blockID)
        }
        trace("stopped after \(accepted) connection(s)")
    }

    /// The longest `stop()` waits for the connections and a block being made.
    static let stopWait: Duration = .seconds(2)

    /// Runs `work` and returns when it is done or `limit` has passed, whichever comes first (the
    /// work goes on in the background).
    static func wait(atMost limit: Duration, for work: @escaping @Sendable () async -> Void) async {
        let gate = OneShot<Void>()
        let worker = Task {
            await work()
            gate.finish(.success(()))
        }
        let timer = Task {
            try? await Task.sleep(for: limit)
            gate.finish(.success(()))
        }
        _ = try? await gate.value()
        timer.cancel()
        _ = worker
    }

    /// Returns once no caller is making the block.
    private func drainPreparing() async {
        await acquirePreparing()
        releasePreparing()
    }

    /// The connections relayed now.
    public var connectionCount: Int { connections.count }

    /// How long the tunnel has had no connection; nil while one is open or before it started.
    public func idleDuration() -> Duration? {
        guard state == .running, connections.isEmpty, let idleSince else { return nil }
        return .now - idleSince
    }

    /// Closes this app's tunnel blocks in the session that nobody owns (left by a connection that
    /// ended without `stop()`, such as an app that was killed): only the owner can use one, and an
    /// owner that comes back with its token keeps its block. Best-effort.
    private func sweepOrphans(on control: any ControlTransport) async {
        guard let list = try? await control.request("session.list_blocks", ["session_id": .string(sessionID)]) else {
            return
        }
        for block in list["blocks"]?.arrayValue ?? [] {
            guard let id = block["block_id"]?.stringValue, id != blockID,
                block["flavor"]?.stringValue == Self.dialFlavor,
                block["label"]?.stringValue?.hasPrefix(Self.labelPrefix) == true,
                block["owner"]?.stringValue == nil
            else { continue }
            await closeBlock(id, on: control)
        }
    }

    /// `block.close` on `control`, else on the current connection if there is one (never connects
    /// for it). Best-effort.
    private func closeBlock(_ id: String, on given: (any ControlTransport)? = nil) async {
        var control = given
        if control == nil { control = await controls.existingControl() }
        guard let control else { return }
        do {
            _ = try await control.request(
                "block.close", ["session_id": .string(sessionID), "block_id": .string(id), "undoable": false])
            trace("block \(TrikeLog.short(id)) closed")
        } catch {
            trace("closing block \(TrikeLog.short(id)) failed: \(TrikeLog.describe(error))")
        }
    }

    // MARK: listener

    private func listen() async throws -> Int {
        let parameters = NWParameters.tcp
        // Not `acceptLocalOnly`: on iOS it refuses loopback connections too (it resets
        // them). Bound to 127.0.0.1, only this device can connect.
        if let tcp = parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
        }
        let wanted = NWEndpoint.Port(rawValue: UInt16(clamping: max(requestedLocalPort, 0))) ?? .any
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: wanted)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else {
                connection.cancel()
                return
            }
            Task { await self.accept(connection) }
        }
        let ready = OneShot<Int>()
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: ready.finish(.success(Int(listener.port?.rawValue ?? 0)))
            case .failed(let error): ready.finish(.failure(error))
            case .cancelled: ready.finish(.failure(CancellationError()))
            default: break
            }
        }
        listener.start(queue: queue)
        let port = try await ready.value()
        guard port > 0 else { throw ProtocolViolation("the listener has no port") }
        return port
    }

    private func accept(_ connection: NWConnection) {
        guard state == .running, connections.count < Self.maxConnections else {
            if state == .running { trace("connection refused: \(connections.count) open already") }
            connection.cancel()
            return
        }
        let id = nextConnection
        nextConnection += 1
        accepted += 1
        idleSince = nil
        let local = LocalSocket(connection, queue: queue)
        // Isolated to this actor: it cannot start (and remove itself) before it is stored.
        let task = Task { await self.serve(id, local) }
        connections[id] = Connection(task: task, local: local, stream: nil)
    }

    private func finished(_ id: Int) {
        guard connections.removeValue(forKey: id) != nil else { return }
        if connections.isEmpty { idleSince = .now }
    }

    // MARK: one connection

    private func serve(_ id: Int, _ local: LocalSocket) async {
        defer { finished(id) }
        do {
            try await local.start()
        } catch {
            if state == .running { trace("connection \(id) did not start: \(TrikeLog.describe(error))") }
            local.reset()
            return
        }
        var retried = false
        while true {
            let stream: any BytesStream
            let streamBlock: String
            do {
                (stream, streamBlock) = try await openStream()
            } catch {
                if !Task.isCancelled, state == .running {
                    trace("connection \(id) could not open a stream: \(TrikeLog.describe(error))")
                }
                local.reset()
                return
            }
            guard state == .running, !Task.isCancelled, connections[id] != nil else {
                stream.cancel()
                local.reset()
                return
            }
            connections[id]?.stream = stream
            let outcome = await Self.relay(local, stream, closeTimeout: closeTimeout, mayRetry: !retried)
            TrikeLog.detail("forward", "port \(targetPort): connection \(id) ended, close code \(outcome.code)")
            if Self.refusalCodes.contains(outcome.code), streamBlock == blockID, refusedBlock != streamBlock {
                // Rex hands out tickets for a block this client no longer owns, then closes the stream.
                trace("stream refused with close code \(outcome.code): the block is made again")
                refusedBlock = streamBlock
            }
            guard outcome.retry else { return }
            // Nothing went either way yet: the same local connection goes on over the new block.
            guard state == .running, !Task.isCancelled, connections[id] != nil else {
                local.reset()
                return
            }
            retried = true
        }
    }

    /// Close codes of a stream on a block that is not (or no longer) this client's: 4006 (seen on
    /// Rex 1.0.1 for a block another client owned; not in the API document) and 4000
    /// `block closed`.
    static let refusalCodes: Set<Int> = [4000, 4006]

    /// A ticket for a new stream on the tunnel block, and the stream opened on it, with the block
    /// it is on. A `data.connect` that Rex refuses (the block is gone) makes the block again, once.
    private func openStream() async throws -> (any BytesStream, String) {
        var recreated = false
        var failed: String?
        while true {
            let (control, blockID) = try await ready(replacing: failed)
            let ticket: String
            do {
                let result = try await control.request(
                    "data.connect",
                    [
                        "session_id": .string(sessionID), "block_id": .string(blockID),
                        "data_ref_id": .string("conn:\(UUID().uuidString.lowercased())"),
                        "subprotocol": .string(DataHandshake.subprotocolBytes),
                    ])
                guard let value = result["ticket"]?.stringValue, !value.isEmpty else {
                    throw ProtocolViolation("data.connect returned no ticket")
                }
                ticket = value
            } catch let error as RexError where !recreated && Self.isOwnerLoss(error) {
                trace("data.connect refused (\(error.code)): making the block again")
                recreated = true
                failed = blockID
                continue
            }
            try Task.checkCancellation()
            let stream = makeStream(try await endpoint())
            do {
                try await stream.open(ticket: ticket)
            } catch {
                stream.cancel()
                throw error
            }
            return (stream, blockID)
        }
    }

    /// Rex's answers to `data.connect` that mean the block is gone or not ours: not found (closed),
    /// or a permission refusal (another owner).
    static func isOwnerLoss(_ error: RexError) -> Bool {
        ownerLossCodes.contains(error.code)
    }

    static let ownerLossCodes: Set<String> = [
        "not_found", "block_not_found", "permission_denied", "forbidden", "not_owner", "unauthorized",
    ]

    /// The current control connection attached to the session, and the tunnel block (made if
    /// there is none, or made again if it is `failed` or its owner is no longer this client). One
    /// caller at a time.
    private func ready(replacing failed: String?) async throws -> (any ControlTransport, String) {
        await acquirePreparing()
        defer { releasePreparing() }
        // Stopped (the host disconnected, the grace period ended): never connect again for it.
        guard state == .running else { throw CancellationError() }
        let connection = try await controls.connection()
        let control = connection.transport
        guard state == .running else { throw CancellationError() }
        if attached !== control {
            _ = try await control.request("session.attach", ["session_id": .string(sessionID)])
            attached = control
        }
        guard state == .running else { throw CancellationError() }
        if let current = blockID {
            let ownerChanged = blockOwner != nil && connection.clientID != nil && blockOwner != connection.clientID
            guard current == failed || current == refusedBlock || ownerChanged else { return (control, current) }
            guard spendRecreation() else {
                throw TunnelUnavailable(reason: "the tunnel block was made again too often")
            }
            if ownerChanged { trace("the control connection is a new client: making the block again") }
            blockID = nil
            await closeBlock(current, on: control)  // ownerless now, or ours but refusing streams
        }
        let created = try await createBlock(on: control)
        guard state == .running else {
            await closeBlock(created, on: control)
            throw CancellationError()
        }
        blockID = created
        blockOwner = connection.clientID
        return (control, created)
    }

    /// Takes one from the budget of block re-makes (`maxRecreations` per `recreationWindow`, across
    /// the tunnel); false when it is spent: a block that keeps failing is not made in a loop.
    private func spendRecreation() -> Bool {
        let now = ContinuousClock.now
        recreations.removeAll { now - $0 > Self.recreationWindow }
        guard recreations.count < Self.maxRecreations else {
            trace("not making the block again: \(recreations.count) times in the last minute")
            return false
        }
        recreations.append(now)
        return true
    }

    static let maxRecreations = 3
    static let recreationWindow: Duration = .seconds(60)

    private func createBlock(on control: any ControlTransport) async throws -> String {
        var options: [String: JSONValue] = ["host": .string(targetHost), "port": .int(targetPort)]
        if let localPort { options["client_address"] = .string("127.0.0.1:\(localPort)") }
        let result = try await control.request(
            "session.new_block",
            [
                "session_id": .string(sessionID), "flavor": .string(Self.dialFlavor), "options": .object(options),
                "label": .string("\(Self.labelPrefix)\(targetPort)"),
            ])
        guard let id = result["block_id"]?.stringValue, !id.isEmpty else {
            throw ProtocolViolation("session.new_block returned no block")
        }
        trace("block \(TrikeLog.short(id)) created")
        return id
    }

    private func acquirePreparing() async {
        guard preparing else {
            preparing = true
            return
        }
        await withCheckedContinuation { preparingWaiters.append($0) }
    }

    /// Hands the turn to the next waiter, else frees it.
    private func releasePreparing() {
        if preparingWaiters.isEmpty {
            preparing = false
        } else {
            preparingWaiters.removeFirst().resume()
        }
    }

    // MARK: the byte pump

    private enum Half: Sendable {
        /// Up: the local side sent EOF and our direction was finished (or the stream refused more,
        /// which the down side reports).
        case upDone
        /// The local socket failed (reset by the app, or an error).
        case localFailed
        /// Down: the peer's empty message; the local socket was half-closed.
        case remoteFinished
        /// Down: the stream's connection ended with this close code (0: no close frame).
        case remoteClosed(Int)
    }

    /// How a relay ended: the stream's close code (0 if none), and whether the local connection
    /// was left open for another stream (`retry`).
    struct RelayOutcome: Sendable, Equatable {
        let code: Int
        let retry: Bool
    }

    /// What has gone through a relay so far.
    private final class Traffic: Sendable {
        private let touched = Mutex(false)
        /// Something was read from either side (bytes, or an end of direction).
        func touch() { touched.withLock { $0 = true } }
        var untouched: Bool { touched.withLock { !$0 } }
    }

    /// Pumps both ways until the connection is over. 1000 closes the local socket normally;
    /// anything else resets it. With `mayRetry`, a stream refused (`refusalCodes`) before anything
    /// went either way leaves the local socket open (`retry`): its unread bytes wait for the next
    /// stream.
    static func relay(_ local: LocalSocket, _ stream: any BytesStream, closeTimeout: Duration, mayRetry: Bool)
        async -> RelayOutcome
    {
        let traffic = Traffic()
        return await withTaskGroup(of: Half.self) { group in
            group.addTask { await pumpUp(local, stream, traffic) }
            group.addTask { await pumpDown(local, stream, traffic) }
            var upDone = false
            var downDone = false
            while !(upDone && downDone), let half = await group.next() {
                switch half {
                case .upDone: upDone = true
                case .remoteFinished: downDone = true
                case .remoteClosed(let code):
                    stream.cancel()
                    if mayRetry, refusalCodes.contains(code), traffic.untouched, !upDone {
                        group.cancelAll()  // the pending local read stays for the next stream
                        return RelayOutcome(code: code, retry: true)
                    }
                    if code == 1000 { local.close() } else { local.reset() }
                    group.cancelAll()
                    return RelayOutcome(code: code, retry: false)
                case .localFailed:
                    stream.cancel()
                    local.reset()
                    group.cancelAll()
                    return RelayOutcome(code: 0, retry: false)
                }
            }
            let code = await stream.waitForClose(timeout: closeTimeout)
            if code == 1000 { local.close() } else { local.reset() }
            stream.cancel()
            return RelayOutcome(code: code, retry: false)
        }
    }

    /// Local → stream: the next chunk is read only after the stream took the last one.
    private static func pumpUp(_ local: LocalSocket, _ stream: any BytesStream, _ traffic: Traffic) async -> Half {
        while true {
            let chunk: LocalSocket.Chunk
            do {
                chunk = try await local.receive(maximum: FileTransfer.chunkSize)
            } catch {
                return .localFailed
            }
            traffic.touch()
            if let data = chunk.data, !data.isEmpty {
                do {
                    try await stream.send(data)
                } catch {
                    return .upDone  // the stream ended: the down side has its close code
                }
            }
            if chunk.isEOF {
                try? await stream.finish()
                return .upDone
            }
        }
    }

    /// Stream → local: the next message is taken only after the local socket took the last one.
    private static func pumpDown(_ local: LocalSocket, _ stream: any BytesStream, _ traffic: Traffic) async -> Half {
        while true {
            let data: Data?
            do {
                data = try await stream.receive()
            } catch {
                return .remoteClosed(0)  // cancelled
            }
            guard let data else {
                if let code = await stream.closeCode() { return .remoteClosed(code) }
                traffic.touch()
                do {
                    try await local.finishWriting()
                } catch {
                    return .localFailed
                }
                return .remoteFinished
            }
            traffic.touch()
            do {
                try await local.send(data)
            } catch {
                return .localFailed
            }
        }
    }
}

/// The tunnel cannot serve a connection now (a fixed phrase, safe to log).
public struct TunnelUnavailable: Error, CustomStringConvertible, LogDescribable, Sendable {
    public let reason: String
    public var description: String { reason }
    public var logDescription: String { reason }
}

/// A result set once (later ones are ignored), and waited for.
final class OneShot<Value: Sendable>: Sendable {
    private let state = Mutex<(result: Result<Value, any Error>?, waiter: CheckedContinuation<Value, any Error>?)>((nil, nil))

    func finish(_ result: Result<Value, any Error>) {
        let waiter = state.withLock { state -> CheckedContinuation<Value, any Error>? in
            guard state.result == nil else { return nil }
            state.result = result
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter?.resume(with: result)
    }

    func value() async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            let result = state.withLock { state -> Result<Value, any Error>? in
                if let result = state.result { return result }
                state.waiter = continuation
                return nil
            }
            if let result { continuation.resume(with: result) }
        }
    }
}

/// One accepted local TCP connection, with async reads and writes. A task cancelled while it
/// waits in `start` or `send` closes the connection; one cancelled in `receive` leaves the read
/// for the next call.
final class LocalSocket: Sendable {
    struct Chunk: Sendable {
        let data: Data?
        /// The peer closed its sending side (after `data`).
        let isEOF: Bool
    }

    private let connection: NWConnection
    private let queue: DispatchQueue

    init(_ connection: NWConnection, queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
    }

    /// Starts the accepted connection; returns once it is ready.
    func start() async throws {
        let ready = OneShot<Int>()
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready: ready.finish(.success(0))
            case .failed(let error): ready.finish(.failure(error))
            case .cancelled: ready.finish(.failure(CancellationError()))
            default: break
            }
        }
        connection.start(queue: queue)
        let connection = self.connection
        _ = try await withTaskCancellationHandler {
            try await ready.value()
        } onCancel: {
            connection.cancel()
        }
    }

    /// The read in flight. A waiter cancelled meanwhile leaves it here, so its bytes go to the
    /// next `receive` (the connection is not touched: a relay that gives up a refused stream hands
    /// the socket to the next one). Closing or resetting the socket ends it.
    private let pendingRead = Mutex<Task<Chunk, any Error>?>(nil)

    /// The next bytes (at most `maximum`), and whether the peer finished sending. Cancelling the
    /// waiting task throws `CancellationError` but keeps the read for the next call.
    func receive(maximum: Int) async throws -> Chunk {
        let connection = self.connection
        let read = pendingRead.withLock { pending -> Task<Chunk, any Error> in
            if let pending { return pending }
            let task = Task { try await Self.read(connection, maximum: maximum) }
            pending = task
            return task
        }
        let gate = OneShot<Chunk>()
        Task {
            do {
                gate.finish(.success(try await read.value))
            } catch {
                gate.finish(.failure(error))
            }
        }
        let chunk = try await withTaskCancellationHandler {
            try await gate.value()
        } onCancel: {
            gate.finish(.failure(CancellationError()))
        }
        pendingRead.withLock { pending in
            if pending == read { pending = nil }
        }
        return chunk
    }

    private static func read(_ connection: NWConnection, maximum: Int) async throws -> Chunk {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Chunk, any Error>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: maximum) { data, _, isComplete, error in
                if let error, data?.isEmpty ?? true {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: Chunk(data: data, isEOF: isComplete))
                }
            }
        }
    }

    /// Returns once the stack has taken `data`.
    func send(_ data: Data) async throws {
        try await write(data, context: .defaultMessage, isComplete: true)
    }

    /// Half-closes: our sending side ends (a FIN); reading goes on.
    func finishWriting() async throws {
        try await write(nil, context: .finalMessage, isComplete: true)
    }

    private func write(_ data: Data?, context: NWConnection.ContentContext, isComplete: Bool) async throws {
        let connection = self.connection
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                connection.send(
                    content: data, contentContext: context, isComplete: isComplete,
                    completion: .contentProcessed { error in
                        if let error {
                            continuation.resume(throwing: error)
                        } else {
                            continuation.resume()
                        }
                    })
            }
        } onCancel: {
            connection.cancel()
        }
    }

    /// Ends the connection normally.
    func close() { connection.cancel() }

    /// Ends the connection at once (a reset): the peer sees the connection fail.
    func reset() { connection.forceCancel() }
}
