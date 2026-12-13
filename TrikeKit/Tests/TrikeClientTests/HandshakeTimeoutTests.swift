import Foundation
import Network
import Testing
import TrikeClient

/// A TCP server on 127.0.0.1 that accepts connections and never answers, so every handshake hangs.
final class SilentServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "silent-server")
    private let lock = NSLock()
    private var accepted: [NWConnection] = []
    private var ready: CheckedContinuation<UInt16, Error>?

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    /// Starts listening; returns the port.
    func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [self] connection in
            lock.withLock { accepted.append(connection) }
            connection.start(queue: queue)
        }
        listener.stateUpdateHandler = { [self] state in
            switch state {
            case .ready: finishStart { $0.resume(returning: self.listener.port?.rawValue ?? 0) }
            case .failed(let error): finishStart { $0.resume(throwing: error) }
            default: break
            }
        }
        return try await withCheckedThrowingContinuation { continuation in
            lock.withLock { ready = continuation }
            listener.start(queue: queue)
        }
    }

    private func finishStart(_ body: (CheckedContinuation<UInt16, Error>) -> Void) {
        let continuation = lock.withLock { () -> CheckedContinuation<UInt16, Error>? in
            defer { ready = nil }
            return ready
        }
        if let continuation { body(continuation) }
    }

    func stop() {
        listener.cancel()
        for connection in lock.withLock({ accepted }) { connection.cancel() }
    }
}

@Test func controlConnectTimesOut() async throws {
    let server = try SilentServer()
    let port = try await server.start()
    defer { server.stop() }
    let endpoint = try ServerEndpoint("ws://127.0.0.1:\(port)")
    let start = ContinuousClock.now
    await #expect(throws: RequestTimedOut.self) {
        _ = try await ControlClient.connect(to: endpoint, timeout: .milliseconds(500))
    }
    #expect(ContinuousClock.now - start < .seconds(5))
}

@Test func controlConnectCanBeCancelled() async throws {
    let server = try SilentServer()
    let port = try await server.start()
    defer { server.stop() }
    let endpoint = try ServerEndpoint("ws://127.0.0.1:\(port)")
    let start = ContinuousClock.now
    let task = Task { try await ControlClient.connect(to: endpoint, timeout: .seconds(30)) }
    try await Task.sleep(for: .milliseconds(300))
    task.cancel()
    await #expect(throws: CancellationError.self) { _ = try await task.value }
    #expect(ContinuousClock.now - start < .seconds(5))
}

/// A WebSocket server on 127.0.0.1 that answers every control hello at once with a welcome (or
/// `reply`). With `autoReplyPing` false it never answers a ping.
final class WelcomeServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "welcome-server")
    private let lock = NSLock()
    private var accepted: [NWConnection] = []
    private var closes: [Int] = []
    private let reply: String

    /// The close codes of the close frames received so far, in order.
    var closeCodes: [Int] { lock.withLock { closes } }

    init(autoReplyPing: Bool = true, reply: String = #"{"type":"welcome","protocol":"rex.control.v1","api_revision":31}"#)
        throws
    {
        self.reply = reply
        let webSocket = NWProtocolWebSocket.Options()
        webSocket.autoReplyPing = autoReplyPing
        webSocket.setClientRequestHandler(DispatchQueue(label: "welcome-server-upgrade")) { subprotocols, _ in
            .init(status: .accept, subprotocol: subprotocols.first)
        }
        let parameters = NWParameters.tcp
        parameters.defaultProtocolStack.applicationProtocols.insert(webSocket, at: 0)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    /// Starts listening; returns the port.
    func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [self] connection in
            lock.withLock { accepted.append(connection) }
            connection.start(queue: queue)
            receive(on: connection)
        }
        listener.start(queue: queue)
        while (listener.port?.rawValue ?? 0) == 0 { try await Task.sleep(for: .milliseconds(10)) }
        return listener.port?.rawValue ?? 0
    }

    private func receive(on connection: NWConnection) {
        connection.receiveMessage { [self] content, context, _, error in
            let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
            let opcode = (metadata as? NWProtocolWebSocket.Metadata)?.opcode
            // A client that cancels right after its close frame makes our automatic reply fail:
            // the close frame then comes with EPIPE, and still counts.
            if error != nil && content == nil && opcode != .close { return }
            if opcode == .close {
                if case .protocolCode(let code) = (metadata as? NWProtocolWebSocket.Metadata)?.closeCode {
                    lock.withLock { closes.append(Int(code.rawValue)) }
                }
                return
            }
            guard opcode == .text else {
                receive(on: connection)  // a ping (not answered) or pong
                return
            }
            let text = NWProtocolWebSocket.Metadata(opcode: .text)
            connection.send(
                content: Data(reply.utf8), contentContext: .init(identifier: "welcome", metadata: [text]),
                isComplete: true, completion: .idempotent)
            receive(on: connection)
        }
    }

    func stop() {
        listener.cancel()
        for connection in lock.withLock({ accepted }) { connection.cancel() }
    }
}

@Test func controlConnectSurvivesItsTimer() async throws {
    let server = try WelcomeServer()
    let port = try await server.start()
    defer { server.stop() }
    let client = try await ControlClient.connect(
        to: try ServerEndpoint("ws://127.0.0.1:\(port)"), timeout: .milliseconds(300))
    try await Task.sleep(for: .milliseconds(600))  // well past the handshake deadline
    #expect(await client.isClosed == false)
    await client.close()
    #expect(await client.isClosed)
    let deadline = ContinuousClock.now + .seconds(2)
    while server.closeCodes.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
    #expect(server.closeCodes == [1000])
    // A call after close() reports the client's own close, not the transport error that followed.
    do {
        _ = try await client.call("session.list")
        Issue.record("call after close() succeeded")
    } catch let closed as ConnectionClosed {
        #expect(closed.code == 1000)
    }
}

@Test func dataHandshakeTimesOut() async throws {
    let server = try SilentServer()
    let port = try await server.start()
    defer { server.stop() }
    let data = DataClient(endpoint: try ServerEndpoint("ws://127.0.0.1:\(port)"), handshakeTimeout: .milliseconds(500))
    let start = ContinuousClock.now
    // Any 22-character base64url string decodes to a 16-byte ticket.
    await #expect(throws: RequestTimedOut.self) { try await data.open(ticket: "AAAAAAAAAAAAAAAAAAAAAA") }
    #expect(ContinuousClock.now - start < .seconds(5))
    #expect(await data.lastClose != nil)
}
