import Foundation
import Network
import TrikeProtocol

/// One data connection (`/api/data`, subprotocol `rex.data.terminal.v1`) with an exact byte count.
///
/// The server counts every byte it has sent as delivered and never sends one twice, so every message
/// that arrives must be handed out and counted, including ones that arrive after the connection was
/// dropped. `drop()` (and `resume()` without one) therefore drains instead of cutting off: it sends a
/// 1001 close, and the socket keeps reading into its own buffer, whether or not anyone calls
/// `receive()`, until the server's close frame arrives. `receive()` hands out those messages, then
/// returns nil. `resume()` waits for a `receive()` still in flight, takes whatever is left of the
/// drain itself (handing it out through later `receive()` calls, before the new connection's bytes),
/// and only then takes the count.
///
/// A drain that sees no message for `WebSocket.drainIdleTimeout` (2.5 s), buffers more than
/// `WebSocket.drainByteCap` (8 MiB), or runs longer than `WebSocket.drainCap` (10 s), is cut off and `lastDrainCutOff` is set. `resume()` still sends the
/// RESUME: the server is the judge, and rejects it with 0x03 if bytes were lost; callers fall back to
/// a new ticket and HELLO.
public actor DataClient {
    public private(set) var welcome: Welcome?
    /// Stream bytes received so far, across resumes: handed out by `receive()`, or drained by
    /// `resume()` and queued for it.
    public private(set) var received: UInt64 = 0
    /// The last drain of a dropped connection ended by timeout, before the server's close frame,
    /// so the RESUME count may be short. Reset when the next drain starts.
    public private(set) var lastDrainCutOff = false

    private let endpoint: ServerEndpoint
    /// The established connection `receive()` reads; nil before `open()` and once retired.
    private var socket: WebSocket?
    /// A connection `drop()`/`resume()` retired: our close is out, and what the server sent before
    /// seeing it is still arriving. Kept until the drain is finished, so `close()` can cut it off.
    private var draining: WebSocket?
    /// A handshake in flight, kept out of `socket` so `receive()` cannot take its WELCOME.
    private var connecting: WebSocket?
    /// The most recent connection attempt, kept after it is retired for `closeInfo`.
    private var lastSocket: WebSocket?
    /// Messages `resume()` drained itself: already counted, handed out by `receive()` first.
    private var carried: [[UInt8]] = []
    /// `receive()` calls suspended on a socket.
    private var receivesInFlight = 0
    /// `resume()`/`open()` calls waiting for `receivesInFlight` to reach zero.
    private var settleWaiters: [CheckedContinuation<Void, Never>] = []
    /// Bumped by `close()`; `open()` and `resume()` check it after every suspension.
    private var closeGeneration = 0
    /// `resume()` is past its wait for in-flight receives: `receive()` returns nil until it is done.
    private var resuming = false
    /// A handshake the timer aborted; `handshake()` turns its failure into `RequestTimedOut`.
    private var timedOut: WebSocket?

    /// Limit for one HELLO/RESUME handshake: TLS, WebSocket upgrade and the WELCOME/REJECT.
    private let handshakeTimeout: Duration
    /// Pings on every connection once its handshake is done (see `WebSocket.startKeepalive`).
    private let keepalive: Keepalive?

    public init(endpoint: ServerEndpoint, handshakeTimeout: Duration = .seconds(10)) {
        self.init(endpoint: endpoint, handshakeTimeout: handshakeTimeout, keepalive: .standard)
    }

    /// With the keepalive timing given (tests); nil turns it off.
    init(endpoint: ServerEndpoint, handshakeTimeout: Duration = .seconds(10), keepalive: Keepalive?) {
        self.endpoint = endpoint
        self.handshakeTimeout = handshakeTimeout
        self.keepalive = keepalive
    }

    @discardableResult
    public func open(ticket: String) async throws -> Welcome {
        let generation = closeGeneration
        retire(.goingAway, drain: false)  // a new stream: what the old one still sends is of no use
        await settle()
        try checkNotClosed(since: generation, in: "open()")
        carried = []
        lastDrainCutOff = false
        let (s, w) = try await handshake(DataHandshake.hello(ticket: ticket))
        guard closeGeneration == generation else {
            s.close(.normalClosure)
            throw closedDuring("open()")
        }
        socket = s
        welcome = w
        received = 0
        if let keepalive { s.startKeepalive(keepalive) }
        return w
    }

    /// Continues the stream on a new connection.
    ///
    /// `count` overrides the byte count (experiments only, e.g. Mirror's `--resume-skew`). Read
    /// `received` for it only after `receive()` has returned nil following `drop()`: by then the
    /// drain is finished and the count is final. Without `count`, `resume()` takes it itself after
    /// finishing the drain.
    @discardableResult
    public func resume(count: UInt64? = nil) async throws -> Welcome {
        guard let current = welcome else { throw ProtocolViolation("resume() before open()") }
        let generation = closeGeneration
        retire(.goingAway, drain: true)
        // A receive() still reading the retired connection counts what it gets; wait for it, then
        // take the rest of the drain here. After that `received` cannot change until the new
        // socket is installed.
        await settle()
        try checkNotClosed(since: generation, in: "resume()")
        resuming = true
        defer { resuming = false }
        if let d = draining { try await drainIntoCarried(d) }
        try checkNotClosed(since: generation, in: "resume()")
        let (s, w) = try await handshake(DataHandshake.resume(token: current.token, received: count ?? received))
        guard closeGeneration == generation else {
            s.close(.normalClosure)
            throw closedDuring("resume()")
        }
        guard w.nonce == current.nonce else {
            s.close(.protocolError)
            throw ProtocolViolation("RESUME returned nonce \(w.nonce), expected \(current.nonce)")
        }
        socket = s
        welcome = w
        if let keepalive { s.startKeepalive(keepalive) }
        return w
    }

    /// The next stream chunk, or nil once the connection has closed or been retired. After `drop()`
    /// it keeps returning (and counting) what the server sent before it saw the close, then nil.
    ///
    /// Returns nil at once while `resume()` is draining or handshaking; whatever the drain still
    /// held comes out of the calls after `resume()` returns. Don't call it concurrently with
    /// `resume()` and expect data: run the receive loop until nil, then resume, then receive again.
    public func receive() async throws -> [UInt8]? {
        if resuming { return nil }
        if !carried.isEmpty { return carried.removeFirst() }
        guard let s = socket ?? draining else { return nil }
        receivesInFlight += 1
        defer { receiveFinished() }
        let message: WebSocket.Message
        do {
            message = try await s.receive()
        } catch is ConnectionClosed {
            if draining === s { finishDrain(s) }
            return nil
        }
        guard case .data(let data) = message else { throw ProtocolViolation("text message on a data connection") }
        // Counted even if `s` was retired meanwhile: the server considers these bytes delivered.
        // resume() waits for this call to finish before it reads `received`.
        received += UInt64(data.count)
        return [UInt8](data)
    }

    private func receiveFinished() {
        receivesInFlight -= 1
        guard receivesInFlight == 0 else { return }
        let waiters = settleWaiters
        settleWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    /// Waits until no `receive()` is suspended. A caller's receive loop may keep reading a draining
    /// connection, so this returns once the drain has ended or the loop pauses between receives.
    private func settle() async {
        while receivesInFlight > 0 {
            await withCheckedContinuation { settleWaiters.append($0) }
        }
    }

    /// Takes everything left of a drain, counting and queueing each message for `receive()`.
    private func drainIntoCarried(_ s: WebSocket) async throws {
        while true {
            let message: WebSocket.Message
            do {
                message = try await s.receive()
            } catch is ConnectionClosed {
                finishDrain(s)
                return
            }
            guard case .data(let data) = message else {
                s.close(.protocolError)
                finishDrain(s)
                throw ProtocolViolation("text message on a data connection")
            }
            received += UInt64(data.count)
            carried.append([UInt8](data))
        }
    }

    private func finishDrain(_ s: WebSocket) {
        if draining === s { draining = nil }
        if s.drainCutOff { lastDrainCutOff = true }
    }

    private func checkNotClosed(since generation: Int, in method: String) throws {
        if closeGeneration != generation { throw closedDuring(method) }
    }

    private func closedDuring(_ method: String) -> ConnectionClosed {
        ConnectionClosed(code: 1000, reason: nil, underlying: "close() was called during \(method)")
    }

    public var closeInfo: String {
        guard let lastSocket else { return "not connected" }
        return "\(lastSocket.closeCode) \(lastSocket.closeReason ?? "")"
    }

    /// How the most recent connection ended; nil before the first `open()` and while it is still
    /// open or draining. `code` is the server's close code once its close frame arrived (4000 =
    /// block closed), else the one we sent (1000 after `close()`), 0 if neither (the network failed).
    public var lastClose: ConnectionClosed? {
        guard let lastSocket, let reason = lastSocket.endReason else { return nil }
        return ConnectionClosed(code: lastSocket.closeCode, reason: lastSocket.closeReason, underlying: reason)
    }

    /// Closes with 1001 (going away), which leaves the stream waiting for a RESUME. `receive()` keeps
    /// returning what was already on its way, then nil.
    public func drop() {
        retire(.goingAway, drain: true)
    }

    /// Closes with 1000, which ends the stream on the server. Cuts off a drain, drops what `resume()`
    /// had queued from it, and makes an `open()` or `resume()` in progress throw; `receive()` then
    /// returns nil.
    public func close() {
        closeGeneration += 1
        carried = []
        retire(.normalClosure, drain: false)
    }

    /// Closes any handshake in flight and the current connection. With `drain` the current connection
    /// moves to `draining` (close sent, still read); otherwise it, and any earlier drain, is cut off.
    private func retire(_ code: NWProtocolWebSocket.CloseCode.Defined, drain: Bool) {
        connecting?.close(code)
        connecting = nil
        if drain, let s = socket {
            draining?.close(code)
            draining = s
            lastDrainCutOff = false
            s.drain(code)
        } else {
            socket?.close(code)
            if !drain {
                draining?.close(code)
                draining = nil
            }
        }
        socket = nil
    }


    /// Called by the handshake timer: aborts the handshake on `s` if it is still running.
    private func handshakeTimedOut(_ s: WebSocket) {
        guard connecting === s else { return }
        timedOut = s
        connecting = nil
        s.close(.goingAway)
    }

    /// Runs HELLO/RESUME on a new socket. The caller installs the socket; on any throw it is closed.
    /// TLS, the WebSocket upgrade and the server's reply must all arrive within `handshakeTimeout`.
    private func handshake(_ first: [UInt8]) async throws -> (WebSocket, Welcome) {
        let s = try WebSocket(
            url: endpoint.url("/api/data"), subprotocol: DataHandshake.subprotocolTerminal, proxy: endpoint.proxy)
        connecting = s
        lastSocket = s
        let limit = handshakeTimeout
        let timer = Task { [weak self] in
            try? await Task.sleep(for: limit)
            guard !Task.isCancelled else { return }
            await self?.handshakeTimedOut(s)
        }
        defer {
            timer.cancel()
            if connecting === s { connecting = nil }
        }
        let reply: [UInt8]
        do {
            try await s.send(bytes: first)
            let message = try await s.receive()
            guard connecting === s else {
                throw ConnectionClosed(code: s.closeCode, reason: s.closeReason, underlying: "handshake aborted")
            }
            guard case .data(let data) = message else {
                s.close(.protocolError)
                throw ProtocolViolation("handshake reply was not binary")
            }
            reply = [UInt8](data)
        } catch {
            s.close(.goingAway)  // no-op if already closed above
            if timedOut === s {
                timedOut = nil
                throw RequestTimedOut(method: "data handshake")
            }
            throw error
        }
        let parsed: HandshakeReply
        do {
            parsed = try DataHandshake.parseReply(reply)
        } catch {
            s.close(.protocolError)
            throw error
        }
        switch parsed {
        case .welcome(let w):
            return (s, w)
        case .reject(let code):
            s.close(.normalClosure)
            throw DataRejected(code: code)
        }
    }
}

/// HELLO with the given ticket (or a fresh one); on REJECT 0x01 (stale ticket) fetch a new one once.
public func openTerminalStream(
    control: ControlClient, endpoint: ServerEndpoint, sessionID: String, blockID: String, ticket: String?
) async throws -> DataClient {
    let data = DataClient(endpoint: endpoint)
    let first: String
    if let ticket {
        first = ticket
    } else {
        first = try await control.newTicket(sessionID: sessionID, blockID: blockID)
    }
    do {
        try await data.open(ticket: first)
    } catch let rejected as DataRejected where rejected.code == 0x01 {
        try await data.open(ticket: try await control.newTicket(sessionID: sessionID, blockID: blockID))
    }
    return data
}
