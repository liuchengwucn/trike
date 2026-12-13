import Foundation
import Synchronization
import TrikeProtocol

/// One rex.data.bytes.v1 stream: HELLO with a ticket, then raw bytes both ways. An empty binary
/// message ends the sender's direction; the stream succeeded only if it closes with 1000.
///
/// No RESUME and no keepalive of our own: transfers are short, and a failed one is retried from
/// scratch with a new ticket. After the WELCOME a reader keeps a read pending for the stream's
/// whole life: Network.framework only parses incoming frames (the server's close, and its pings,
/// which it answers) while a read is pending. The reader queues what the peer sends for
/// `receive()` and records the close code the moment the connection ends, so `send` fails fast
/// after the server has closed, and a close that comes while we are still sending is seen.
///
/// The queue is bounded (`Inbox.maxMessages` / `maxBytes`): while it is full the reader pauses (no
/// read pending, so the server's sends back up into TCP) until `receive()` takes a message. A
/// download is thus held to what the consumer writes, never to the network's pace in memory.
/// `waitForClose` stops the queueing: what the peer still sends is dropped.
///
/// A task cancelled while it waits in `open`, `send`, `finish`, `receive` or `waitForClose` cancels
/// the stream.
public actor BytesClient {
    private let endpoint: ServerEndpoint
    private let handshakeTimeout: Duration
    /// The connection and its end; reachable from the nonisolated `cancel()` and the reader.
    private let slot = SlotBox()
    /// The reader's queue: the peer's messages; an empty one is its end of direction. Finished when
    /// the connection ends.
    private let inbox = Inbox()
    private var reader: Task<Void, Never>?
    /// The peer's empty message (or the end of the connection) has been seen.
    private var peerFinished = false

    private final class SlotBox: Sendable {
        let mutex = Mutex(Slot())
        func withLock<R: Sendable>(_ body: (inout Slot) -> R) -> R { mutex.withLock { body(&$0) } }
    }

    private struct Slot {
        var socket: WebSocket?
        var cancelled = false
        /// The connection has ended (no more messages, sends fail).
        var ended = false
        /// The server's close code once the connection has ended (0: none, e.g. a network drop).
        var closeCode = 0
        var closeReason: String?
    }

    public init(endpoint: ServerEndpoint, handshakeTimeout: Duration = .seconds(10)) {
        self.endpoint = endpoint
        self.handshakeTimeout = handshakeTimeout
    }

    /// HELLO → WELCOME. Throws `DataRejected` on a REJECT, `RequestTimedOut` if the connection,
    /// the upgrade and the reply take longer than `handshakeTimeout`, and `CancellationError`
    /// after `cancel()`. Call it once.
    public func open(ticket: String) async throws {
        let hello = try DataHandshake.hello(ticket: ticket)
        let s = try WebSocket(
            url: endpoint.url("/api/data"), subprotocol: DataHandshake.subprotocolBytes, proxy: endpoint.proxy,
            emptyMessageAfterClose: true)
        let installed = slot.withLock { slot -> Bool in
            guard !slot.cancelled, slot.socket == nil else { return false }
            slot.socket = s
            return true
        }
        guard installed else {
            s.abort()
            throw CancellationError()
        }
        let timedOut = Mutex(false)
        let limit = handshakeTimeout
        let timer = Task {
            try? await Task.sleep(for: limit)
            guard !Task.isCancelled else { return }
            timedOut.withLock { $0 = true }
            s.abort()
        }
        defer { timer.cancel() }
        let reply: [UInt8]
        do {
            reply = try await withTaskCancellationHandler {
                try await s.send(bytes: hello)
                guard case .data(let data) = try await s.receive() else {
                    s.close(.protocolError)
                    throw ProtocolViolation("handshake reply was not binary")
                }
                return [UInt8](data)
            } onCancel: {
                self.cancel()
            }
        } catch {
            s.abort()
            if timedOut.withLock({ $0 }) { throw RequestTimedOut(method: "bytes handshake") }
            if isCancelled { throw CancellationError() }
            throw error
        }
        // A WELCOME is read by its size only: the terminal stream's nonce means nothing here.
        if reply.first == 0x81 {
            guard reply.count == DataHandshake.welcomeSize else {
                s.close(.protocolError)
                throw ProtocolViolation("WELCOME is \(reply.count) bytes, expected \(DataHandshake.welcomeSize)")
            }
            startReader(on: s)
            return
        }
        let parsed: HandshakeReply
        do {
            parsed = try DataHandshake.parseReply(reply)
        } catch {
            s.close(.protocolError)
            throw error
        }
        if case .reject(let code) = parsed {
            s.close(.normalClosure)
            throw DataRejected(code: code)
        }
    }

    /// Reads the connection until it ends: queues the peer's messages (pausing while the queue is
    /// full), then records the close.
    private func startReader(on s: WebSocket) {
        let slot = self.slot
        let inbox = self.inbox
        reader = Task.detached {
            while true {
                let message: WebSocket.Message
                do {
                    message = try await s.receive()
                } catch {
                    break
                }
                guard case .data(let data) = message else {
                    s.close(.protocolError)  // a text message has no place on a bytes stream
                    continue
                }
                await inbox.push(data)
            }
            slot.withLock {
                $0.ended = true
                $0.closeCode = s.closeCode
                $0.closeReason = s.closeReason
            }
            inbox.finish()
        }
    }

    /// One binary message. Callers chunk (64 KiB, see `FileTransfer.chunkSize`). Throws
    /// `ConnectionClosed` (with the server's close code) once the connection has ended,
    /// `CancellationError` after `cancel()`.
    public func send(_ data: Data) async throws {
        let s = try liveSocket()
        do {
            try await withTaskCancellationHandler {
                try await s.send(data: data)
            } onCancel: {
                self.cancel()
            }
        } catch {
            if isCancelled { throw CancellationError() }
            throw ended() ?? error
        }
    }

    /// The empty message: our direction is done.
    public func finish() async throws {
        try await send(Data())
    }

    /// The next chunk from the peer; nil after its empty message or once the connection has ended
    /// (the close code then says whether it completed). One consumer at a time. Throws
    /// `CancellationError` after `cancel()`.
    public func receive() async throws -> Data? {
        if isCancelled { throw CancellationError() }
        guard reader != nil else { throw ProtocolViolation("bytes stream used before open()") }
        guard !peerFinished else { return nil }
        let inbox = self.inbox
        let data = await withTaskCancellationHandler {
            await inbox.pop()
        } onCancel: {
            self.cancel()
        }
        if isCancelled { throw CancellationError() }
        guard let data, !data.isEmpty else {
            peerFinished = true
            return nil
        }
        return data
    }

    /// Waits for the connection to end and returns the server's close code: 1000 = the transfer
    /// completed. 0 if no close frame came within `timeout` (the connection is then aborted), the
    /// connection failed, or it was cancelled. Messages not yet received are dropped from here on.
    public func waitForClose(timeout: Duration) async -> Int {
        guard let reader, let s = slot.withLock({ $0.socket }) else { return 0 }
        inbox.discard()  // a reader paused on a full queue must go on to the close
        let timer = Task {
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            s.abort()
        }
        defer { timer.cancel() }
        await withTaskCancellationHandler {
            await reader.value
        } onCancel: {
            self.cancel()
        }
        return isCancelled ? 0 : slot.withLock { $0.closeCode }
    }

    /// The server's close code once the connection has ended (0: it ended without a close frame);
    /// nil while it is open.
    public func closeCode() -> Int? {
        slot.withLock { $0.ended ? $0.closeCode : nil }
    }

    /// Ends the connection without a close frame (the transfer does not complete); a later or
    /// pending `open`, `send` or `finish` throws `CancellationError`.
    public nonisolated func cancel() {
        let socket = slot.withLock { slot -> WebSocket? in
            slot.cancelled = true
            return slot.socket
        }
        socket?.abort()
        inbox.finish()  // a waiting `receive` returns, a reader paused on a full queue goes on
    }

    private var isCancelled: Bool { slot.withLock { $0.cancelled } }

    /// The connection's end as an error, once it has ended.
    private func ended() -> ConnectionClosed? {
        slot.withLock {
            $0.ended
                ? ConnectionClosed(code: $0.closeCode, reason: $0.closeReason, underlying: "the bytes stream ended")
                : nil
        }
    }

    private func liveSocket() throws -> WebSocket {
        let (socket, cancelled) = slot.withLock { ($0.socket, $0.cancelled) }
        if cancelled { throw CancellationError() }
        guard let socket, reader != nil else { throw ProtocolViolation("bytes stream used before open()") }
        if let end = ended() { throw end }
        return socket
    }
}

/// The peer's messages between the reader and `receive()`: a FIFO of at most `maxMessages`
/// messages or `maxBytes` bytes. `push` waits while it is full; `pop` waits while it is empty.
/// After `finish()` (the connection ended, or the stream was cancelled) `push` drops and `pop`
/// returns what is left, then nil. After `discard()` `push` drops without waiting.
final class Inbox: Sendable {
    /// 32 messages of at most 64 KiB (Rex's data messages are 1 to 65,536 bytes): 2 MiB.
    static let maxMessages = 32
    static let maxBytes = 2 * 1024 * 1024

    private struct State {
        var messages: [Data] = []
        var head = 0
        var bytes = 0
        var finished = false
        var discarding = false
        var consumers: [CheckedContinuation<Data?, Never>] = []
        var producers: [CheckedContinuation<Void, Never>] = []

        var count: Int { messages.count - head }
        var isFull: Bool { count >= Inbox.maxMessages || bytes >= Inbox.maxBytes }

        mutating func removeFirst() -> Data {
            let data = messages[head]
            messages[head] = Data()
            head += 1
            bytes -= data.count
            if head > 64, head * 2 > messages.count {
                messages.removeFirst(head)
                head = 0
            }
            return data
        }
    }

    private let state = Mutex(State())

    /// Queues `data` (handing it straight to a waiting consumer); waits first while the queue is
    /// full, unless it is finished or discarding.
    func push(_ data: Data) async {
        while true {
            enum Step { case handed(CheckedContinuation<Data?, Never>), queued, dropped, full }
            let step: Step = state.withLock {
                if $0.finished || $0.discarding { return .dropped }
                if !$0.consumers.isEmpty { return .handed($0.consumers.removeFirst()) }
                if $0.isFull { return .full }
                $0.messages.append(data)
                $0.bytes += data.count
                return .queued
            }
            switch step {
            case .handed(let consumer):
                consumer.resume(returning: data)
                return
            case .queued, .dropped:
                return
            case .full:
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    let wait = state.withLock {
                        guard $0.isFull, !$0.finished, !$0.discarding else { return false }
                        $0.producers.append(continuation)
                        return true
                    }
                    if !wait { continuation.resume() }
                }
            }
        }
    }

    /// The oldest message; nil once the queue is finished and empty.
    func pop() async -> Data? {
        await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
            enum Step { case take(Data, [CheckedContinuation<Void, Never>]), end, parked }
            let step: Step = state.withLock {
                if $0.count > 0 {
                    let data = $0.removeFirst()
                    let producers = $0.isFull ? [] : $0.producers
                    if !producers.isEmpty { $0.producers = [] }
                    return .take(data, producers)
                }
                if $0.finished { return .end }
                $0.consumers.append(continuation)
                return .parked
            }
            switch step {
            case .take(let data, let producers):
                for producer in producers { producer.resume() }
                continuation.resume(returning: data)
            case .end:
                continuation.resume(returning: nil)
            case .parked:
                break
            }
        }
    }

    /// No more messages: waiting consumers get nil (once the queue is empty), producers go on.
    func finish() {
        let (consumers, producers) = state.withLock { state in
            state.finished = true
            defer {
                state.consumers = []
                state.producers = []
            }
            return (state.consumers, state.producers)
        }
        for consumer in consumers { consumer.resume(returning: nil) }
        for producer in producers { producer.resume() }
    }

    /// Later messages are dropped, and a producer waiting on a full queue goes on.
    func discard() {
        let producers = state.withLock { state in
            state.discarding = true
            defer { state.producers = [] }
            return state.producers
        }
        for producer in producers { producer.resume() }
    }
}
