import Foundation
import Network
import Synchronization

/// A WebSocket on Network.framework, for the control connection (`rex.control.v1`) and the data
/// connections (`rex.data.terminal.v1`, `rex.data.bytes.v1`), optionally through a SOCKS5 proxy.
/// Every failure surfaces as ConnectionClosed.
///
/// `abort()` ends the connection without a close frame, so the server takes it as a network drop
/// (it keeps a control client for a reconnect-token continue); `close(_:)` sends one.
///
/// URLSessionWebSocketTask can only send a close frame by cancelling the task, which throws away every
/// message it has not handed out yet. The server counts those bytes as delivered, so a RESUME sent
/// after such a close counts too few. `drain(_:)` sends the close frame and keeps reading until the
/// server's close frame arrives, so those messages can still be counted.
///
/// Network.framework finishes the close handshake on its own and then reports the connection as
/// failed (ENOTCONN), but still hands out the messages it buffered before the close frame, each with
/// both content and an error. Those messages count; an error only ends the stream when it comes
/// without content. For the same reason a failed connection is not cancelled until its messages
/// have been read (or the socket is closed or released). One exception, for bytes.v1 sockets only
/// (`emptyMessageAfterClose`): an empty binary message buffered that way has no content at all,
/// just ENOTCONN, and is still a message (the end of the server's direction); the server's close
/// frame follows it.
final class WebSocket: Sendable {
    enum Message: Sendable {
        case data(Data)
        case string(String)
    }

    /// A drain ends early if no message arrives for this long, or once it has run this long in all.
    static let drainIdleTimeout: Double = 2.5
    /// A drain is also cut off once it has buffered this many bytes.
    static let drainByteCap = 8 << 20
    static let drainCap: Double = 10
    static let connectTimeout = 10

    private enum Outcome: Sendable {
        case message(Message)
        case skip
        case end(String)
    }

    private struct State {
        /// The server's close code once its close frame arrived, else the one we sent; 0 if neither.
        var closeCode = 0
        var closeReason: String?
        /// Our close frame is out; don't send another.
        var closing = false
        /// The server's close frame arrived.
        var serverClosed = false
        /// No more messages will come from the connection (buffered ones may still be handed out).
        var finished = false
        var endReason = "connection ended"
        /// The first error the connection reported through its state.
        var failure: String?
        /// That error's domain and code (`systemCode`), for `ConnectionClosed.systemError`.
        var failureCode: String?
        /// A receiveMessage is pending on the connection.
        var reading = false
        /// Draining: an internal loop reads the connection into `buffer`; receive() takes from there.
        var draining = false
        var drainCutOff = false
        var buffer: [Message] = []
        /// Bytes appended to `buffer` by the drain loop.
        var drainedBytes = 0
        var waiters: [CheckedContinuation<Message, Error>] = []
        /// Bumped on every message while draining; an idle timer only fires if it is unchanged.
        var activity = 0
        /// When the last frame of any kind (or a pong) arrived: proof that the connection is alive.
        var lastHeard = DispatchTime.now()
        /// An empty binary message with ENOTCONN has been handed out as a message (`readFrame`).
        var emptyAfterClose = false
    }

    private let connection: NWConnection
    private let emptyMessageAfterClose: Bool
    private let queue = DispatchQueue(label: "trike.websocket")
    private let state = Mutex(State())

    /// `proxy`: a SOCKS5 proxy the connection goes through (the in-app tailnet node); nil = direct.
    /// Throws `InvalidEndpoint` if the proxy's port is out of range. A proxied connection never
    /// falls back to going direct.
    /// `emptyMessageAfterClose`: a content-less binary message that comes with ENOTCONN is taken
    /// (once) as an empty message, not as the end; for bytes.v1, where the empty message ends a
    /// direction (`readFrame`). Off for the control and terminal connections.
    init(url: URL, subprotocol: String, proxy: ProxySettings?, emptyMessageAfterClose: Bool = false) throws {
        self.emptyMessageAfterClose = emptyMessageAfterClose
        let privacy = try proxy.map(Self.privacyContext(for:))
        let options = NWProtocolWebSocket.Options()
        options.autoReplyPing = true
        options.maximumMessageSize = 4 << 20
        options.setSubprotocols([subprotocol])
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = Self.connectTimeout
        let parameters = NWParameters(tls: url.scheme == "wss" ? NWProtocolTLS.Options() : nil, tcp: tcp)
        parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
        if let privacy { parameters.setPrivacyContext(privacy) }
        connection = NWConnection(to: .url(url), using: parameters)
        connection.stateUpdateHandler = { [weak self] state in self?.stateChanged(state) }
        connection.start(queue: queue)
    }

    deinit {
        connection.cancel()
    }

    /// One privacy context per proxy, so connections through the same proxy share its DNS and
    /// TLS session caches. Cleared when it grows past a handful (each tailnet node start brings
    /// new credentials, sometimes a new port).
    private static let privacyContexts = Mutex<[ProxySettings: NWParameters.PrivacyContext]>([:])

    static func privacyContext(for proxy: ProxySettings) throws -> NWParameters.PrivacyContext {
        guard let raw = UInt16(exactly: proxy.port), raw > 0, let port = NWEndpoint.Port(rawValue: raw) else {
            throw InvalidEndpoint(value: "SOCKS5 proxy port \(proxy.port)")
        }
        return privacyContexts.withLock { cache in
            if let context = cache[proxy] { return context }
            var config = ProxyConfiguration(socksv5Proxy: .hostPort(host: .init(proxy.host), port: port))
            config.applyCredential(username: proxy.username, password: proxy.password)
            config.allowFailover = false
            let context = NWParameters.PrivacyContext(description: "trike.proxy")
            context.proxyConfigurations = [config]
            if cache.count >= 8 { cache.removeAll() }
            cache[proxy] = context
            return context
        }
    }

    var closeCode: Int { state.withLock { $0.closeCode } }
    var closeReason: String? { state.withLock { $0.closeReason } }
    /// Why the socket ended, once no more messages will come from it; nil while it is open or draining.
    var endReason: String? { state.withLock { $0.finished ? $0.endReason : nil } }
    /// The drain ended by timeout, before the server's close frame: messages may have been lost.
    var drainCutOff: Bool { state.withLock { $0.drainCutOff } }

    /// The subprotocol the server picked in its upgrade response; nil before the connection is up
    /// or if it picked none.
    var negotiatedSubprotocol: String? {
        let metadata = connection.metadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
        return metadata?.selectedSubprotocol
    }

    func send(bytes: [UInt8]) async throws {
        try await send(Data(bytes), opcode: .binary)
    }

    func send(text: String) async throws {
        try await send(Data(text.utf8), opcode: .text)
    }

    /// One binary message (empty is allowed: bytes.v1 ends a direction with it).
    func send(data: Data) async throws {
        try await send(data, opcode: .binary)
    }

    private func send(_ content: Data, opcode: NWProtocolWebSocket.Opcode) async throws {
        let context = NWConnection.ContentContext(
            identifier: opcode == .text ? "text" : "binary", metadata: [NWProtocolWebSocket.Metadata(opcode: opcode)])
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(
                content: content, contentContext: context, isComplete: true,
                completion: .contentProcessed { error in
                    if let error {
                        continuation.resume(throwing: self.closed(self.failure(or: error)))
                    } else {
                        continuation.resume()
                    }
                })
        }
    }

    /// The next binary or text message. Throws ConnectionClosed once the server's close frame has
    /// arrived (or the connection ended) and every message before it has been handed out.
    func receive() async throws -> Message {
        while true {
            enum Step { case take(Message), end(String), wait, read }
            let step: Step = state.withLock {
                if !$0.buffer.isEmpty { return .take($0.buffer.removeFirst()) }
                if $0.finished { return .end($0.endReason) }
                if $0.draining { return .wait }
                $0.reading = true
                return .read
            }
            switch step {
            case .take(let message):
                return message
            case .end(let reason):
                throw closed(reason)
            case .wait:
                return try await withCheckedThrowingContinuation { continuation in
                    enum Now { case take(Message), end(String), parked }
                    let now: Now = state.withLock {
                        if !$0.buffer.isEmpty { return .take($0.buffer.removeFirst()) }
                        if $0.finished { return .end($0.endReason) }
                        $0.waiters.append(continuation)
                        return .parked
                    }
                    switch now {
                    case .take(let message): continuation.resume(returning: message)
                    case .end(let reason): continuation.resume(throwing: closed(reason))
                    case .parked: break
                    }
                }
            case .read:
                let outcome = await withCheckedContinuation { continuation in
                    readFrame { continuation.resume(returning: $0) }
                }
                // drain() may have started while this read was pending; its loop takes over from here.
                state.withLock { $0.reading = false }
                pull()
                switch outcome {
                case .message(let message): return message
                case .skip: continue
                case .end(let reason): throw closed(reason)
                }
            }
        }
    }

    /// Sends a close frame and cancels the connection without waiting for the server's.
    func close(_ code: NWProtocolWebSocket.CloseCode.Defined) {
        let sendFrame = connection.state == .ready && markClosing(code)
        finish("closed by the client", cutOff: false)
        guard sendFrame else {
            connection.cancel()
            return
        }
        let connection = connection
        queue.asyncAfter(deadline: .now() + 1) { connection.cancel() }
        connection.send(
            content: nil, contentContext: closeContext(code), isComplete: true,
            completion: .contentProcessed { _ in connection.cancel() })
    }

    /// Ends the connection without a close frame, as a network failure would: the server keeps a
    /// control client for 60 s so a reconnect token can continue it. Pending and later receives
    /// throw ConnectionClosed (code 0 unless a close frame had already been exchanged); no close
    /// frame is sent afterwards, even by `close(_:)`.
    func abort() {
        state.withLock { $0.closing = true }
        finish("aborted by the client (no close frame)", cutOff: false)
        connection.forceCancel()
    }

    /// Sends a WebSocket ping; true once its pong arrives, false on an error or after `timeout`.
    /// The pong is only seen while a `receive()` is pending (Network.framework parses incoming
    /// frames only for a pending read).
    func ping(timeout: Duration) async -> Bool {
        let outcome = PingOutcome()
        sendPing { outcome.settle($0) }
        queue.asyncAfter(deadline: .now() + timeout.timeInterval) { outcome.settle(false) }
        return await outcome.wait()
    }

    /// Sends a close frame and reads everything the server sent before it into a buffer that
    /// `receive()` hands out, whether or not anyone is calling it, until the server's close frame
    /// arrives. Cut off if no message arrives for `drainIdleTimeout`, or after `drainCap` in all;
    /// `drainCutOff` then says so.
    func drain(_ code: NWProtocolWebSocket.CloseCode.Defined) {
        switch connection.state {
        case .ready, .failed:
            break  // .failed: the server closed first; its buffered messages are still to be read
        default:
            finish("closed by the client before the connection was up", cutOff: false)
            connection.cancel()
            return
        }
        if connection.state == .ready && markClosing(code) {
            connection.send(
                content: nil, contentContext: closeContext(code), isComplete: true,
                completion: .contentProcessed { _ in })
        }
        state.withLock {
            $0.draining = true
            $0.drainedBytes = 0
        }
        armIdleTimer()
        queue.asyncAfter(deadline: .now() + Self.drainCap) { [weak self] in
            self?.cutOff("drain still running after \(Int(Self.drainCap)) s")
        }
        pull()
    }

    /// Keeps the connection checked while it is open for normal use: once nothing (no frame of any
    /// kind) has arrived for `interval`, a ping; if neither its pong nor any other frame comes
    /// within `timeout`, the connection is ended like a network failure (code 0). So a dead
    /// connection is noticed within `interval + timeout` of the last frame, and a busy one is never
    /// pinged. Pings and pongs never reach `receive()` (`readFrame` skips them), so they are not
    /// counted as stream bytes.
    ///
    /// Relies on a running receive loop: Network.framework only parses incoming frames (and calls
    /// the pong handler) while a `receiveMessage` is pending. Without one the check is
    /// inconclusive and just waits for the next round.
    func startKeepalive(_ keepalive: Keepalive) {
        state.withLock { $0.lastHeard = .now() }
        scheduleKeepalive(keepalive, at: .now() + keepalive.interval.timeInterval)
    }

    // MARK: internals

    /// The socket is open for normal use (not draining, closing or ended).
    private var idle: Bool {
        state.withLock { !$0.finished && !$0.draining && !$0.closing && !$0.serverClosed }
    }

    private func scheduleKeepalive(_ keepalive: Keepalive, at deadline: DispatchTime) {
        queue.asyncAfter(deadline: deadline) { [weak self] in self?.keepaliveCheck(keepalive) }
    }

    private func keepaliveCheck(_ keepalive: Keepalive) {
        guard idle, connection.state == .ready else { return }
        let due = state.withLock { $0.lastHeard } + keepalive.interval.timeInterval
        if DispatchTime.now() < due {
            // Heard from the server lately: look again once it has been quiet for `interval`.
            scheduleKeepalive(keepalive, at: due)
            return
        }
        let sent = DispatchTime.now()
        sendPing { _ in }  // the verdict reads `lastHeard`, which a pong updates
        queue.asyncAfter(deadline: sent + keepalive.timeout.timeInterval) { [weak self] in
            self?.keepaliveVerdict(keepalive, pingSent: sent)
        }
    }

    /// Sends a ping. Its pong (if it comes) updates `lastHeard`; `onPong` gets true then, false
    /// if the pong reports an error or the ping could not be sent.
    private func sendPing(onPong: @escaping @Sendable (Bool) -> Void) {
        let metadata = NWProtocolWebSocket.Metadata(opcode: .ping)
        metadata.setPongHandler(queue) { [weak self] error in
            if error == nil { self?.state.withLock { $0.lastHeard = .now() } }
            onPong(error == nil)
        }
        connection.send(
            content: Data(), contentContext: .init(identifier: "ping", metadata: [metadata]), isComplete: true,
            completion: .contentProcessed { error in if error != nil { onPong(false) } })
    }

    private func keepaliveVerdict(_ keepalive: Keepalive, pingSent: DispatchTime) {
        // A drain or close has its own limits; a connection that is no longer ready ends through
        // the reader, which still hands out what was buffered (and the close code).
        guard idle, connection.state == .ready else { return }
        let (heard, reading) = state.withLock { ($0.lastHeard >= pingSent, $0.reading) }
        if heard {
            keepaliveCheck(keepalive)  // schedules the next look from the new `lastHeard`
        } else if !reading {
            // Nobody is reading, so a pong could not have been seen: no verdict this round.
            scheduleKeepalive(keepalive, at: .now() + keepalive.interval.timeInterval)
        } else {
            finish("nothing heard within \(keepalive.timeout) of a ping", cutOff: false)
            connection.cancel()
        }
    }

    private func stateChanged(_ new: NWConnection.State) {
        switch new {
        case .waiting(let error):
            // .waiting (e.g. connection refused) would retry when the network changes; give up instead.
            record(error)
            connection.cancel()
        case .failed(let error):
            // Not cancelled here: buffered messages may still be waiting to be read (see the type doc).
            record(error)
        default:
            break
        }
    }

    /// One read of the drain loop; it reschedules itself until the connection is finished.
    private func pull() {
        let go = state.withLock { s -> Bool in
            guard s.draining, !s.finished, !s.reading else { return false }
            s.reading = true
            return true
        }
        guard go else { return }
        readFrame { [self] outcome in
            var handOff: (CheckedContinuation<Message, Error>, Message)?
            var overCap = false
            let more = state.withLock { s -> Bool in
                s.reading = false
                guard case .message(let message) = outcome else { return !s.finished }
                guard !s.finished else { return false }  // cut off meanwhile
                s.activity += 1
                if s.waiters.isEmpty {
                    s.buffer.append(message)
                    switch message {
                    case .data(let d): s.drainedBytes += d.count
                    case .string(let t): s.drainedBytes += t.utf8.count
                    }
                    overCap = s.drainedBytes > Self.drainByteCap
                } else {
                    handOff = (s.waiters.removeFirst(), message)
                }
                return true
            }
            if let (waiter, message) = handOff { waiter.resume(returning: message) }
            if overCap { cutOff("drain buffer over 8 MiB") }
            if case .message = outcome { armIdleTimer() }
            if more { pull() }
        }
    }

    /// Reads one frame and classifies it; on the end of the stream marks the socket finished.
    private func readFrame(_ done: @escaping @Sendable (Outcome) -> Void) {
        connection.receiveMessage { [self] content, context, _, error in
            let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                as? NWProtocolWebSocket.Metadata
            if metadata != nil { state.withLock { $0.lastHeard = .now() } }
            let outcome: Outcome
            switch metadata?.opcode {
            case .binary?:
                if let content {
                    outcome = .message(.data(content))
                } else if let error, emptyMessageAfterClose, case .posix(.ENOTCONN) = error, takeEmptyAfterClose() {
                    // bytes.v1 only: an empty message buffered before a close that Network.framework
                    // has already answered comes with no content and ENOTCONN, and the server's
                    // close frame (with its code) follows it. Taken once as the empty message it is
                    // (the end of the server's direction); a real end shows on the next read.
                    outcome = .message(.data(Data()))
                } else if let error {
                    outcome = .end(failure(or: error))
                } else {
                    outcome = .message(.data(Data()))
                }
            case .text?:
                if let content {
                    outcome = .message(.string(String(decoding: content, as: UTF8.self)))
                } else if let error {
                    outcome = .end(failure(or: error))
                } else {
                    outcome = .message(.string(""))
                }
            case .close?:
                state.withLock {
                    $0.serverClosed = true
                    $0.closeCode = Self.number(metadata!.closeCode)
                    $0.closeReason = content.flatMap { $0.isEmpty ? nil : String(decoding: $0, as: UTF8.self) }
                }
                outcome = .end("server closed the connection")
            case nil:
                outcome = .end(error.map(failure(or:)) ?? "connection ended")
            default:  // ping, pong, continuation
                outcome = error != nil && content == nil ? .end(failure(or: error!)) : .skip
            }
            if case .end(let reason) = outcome {
                finish(reason, cutOff: false)
                connection.cancel()
            }
            done(outcome)
        }
    }

    /// True the first time only (`State.emptyAfterClose`).
    private func takeEmptyAfterClose() -> Bool {
        state.withLock { s in
            defer { s.emptyAfterClose = true }
            return !s.emptyAfterClose
        }
    }

    private func armIdleTimer() {
        let seen = state.withLock { $0.activity }
        queue.asyncAfter(deadline: .now() + Self.drainIdleTimeout) { [weak self] in
            guard let self, state.withLock({ $0.activity == seen }) else { return }
            cutOff("no data for \(Self.drainIdleTimeout) s while draining")
        }
    }

    /// Ends a drain that has not seen the server's close frame.
    private func cutOff(_ reason: String) {
        let cut = state.withLock { !$0.finished && !$0.serverClosed }
        guard cut else { return }
        finish("drain cut off: \(reason)", cutOff: true)
        connection.cancel()
    }

    /// Marks the socket finished and fails every receive() parked on the drain buffer.
    private func finish(_ reason: String, cutOff: Bool) {
        let waiters = state.withLock { s -> [CheckedContinuation<Message, Error>] in
            guard !s.finished else { return [] }
            s.finished = true
            s.endReason = reason
            s.drainCutOff = cutOff
            defer { s.waiters = [] }
            return s.waiters
        }
        for waiter in waiters { waiter.resume(throwing: closed(reason)) }
    }

    /// Marks our close frame as sent; false if one already was.
    private func markClosing(_ code: NWProtocolWebSocket.CloseCode.Defined) -> Bool {
        state.withLock {
            guard !$0.closing, !$0.serverClosed else { return false }
            $0.closing = true
            if $0.closeCode == 0 { $0.closeCode = Int(code.rawValue) }
            return true
        }
    }

    private func closeContext(_ code: NWProtocolWebSocket.CloseCode.Defined) -> NWConnection.ContentContext {
        let metadata = NWProtocolWebSocket.Metadata(opcode: .close)
        metadata.closeCode = .protocolCode(code)
        return NWConnection.ContentContext(identifier: "close", metadata: [metadata])
    }

    /// The connection's own error (e.g. connection refused) rather than the cancellation it caused.
    private func failure(or error: NWError) -> String {
        state.withLock {
            if $0.failureCode == nil { $0.failureCode = Self.systemCode(error) }
            return $0.failure ?? String(describing: error)
        }
    }

    /// The first error the connection reports through its state.
    private func record(_ error: NWError) {
        state.withLock {
            if $0.failure == nil { $0.failure = String(describing: error) }
            if $0.failureCode == nil { $0.failureCode = Self.systemCode(error) }
        }
    }

    /// An error's domain and code, without its text.
    static func systemCode(_ error: NWError) -> String {
        switch error {
        case .posix(let code): "posix \(code.rawValue)"
        case .dns(let code): "dns \(code)"
        case .tls(let code): "tls \(code)"
        default: "network error"  // other domains (Wi-Fi Aware, …) by kind only
        }
    }

    private static func number(_ code: NWProtocolWebSocket.CloseCode) -> Int {
        switch code {
        case .protocolCode(let defined): Int(defined.rawValue)
        case .applicationCode(let value): Int(value)
        case .privateCode(let value): Int(value)
        @unknown default: 0
        }
    }

    private func closed(_ underlying: String) -> ConnectionClosed {
        ConnectionClosed(
            code: closeCode, reason: closeReason, underlying: underlying,
            systemError: state.withLock { $0.failureCode })
    }
}
