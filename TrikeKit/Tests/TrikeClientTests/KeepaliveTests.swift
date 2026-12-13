import Foundation
import Network
import Testing
import TrikeProtocol

@testable import TrikeClient

private let fast = Keepalive(interval: .milliseconds(200), timeout: .milliseconds(300))

/// A data WebSocket server on 127.0.0.1: answers the HELLO with a WELCOME, then sends `afterWelcome`
/// (pings and binary messages, in order), and with `drip` a 1-byte binary message every 50 ms after
/// that. With `autoReplyPing` false it never answers a ping.
final class DataServer: @unchecked Sendable {
    enum Frame {
        case ping
        case binary([UInt8])
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "data-server")
    private let lock = NSLock()
    private var accepted: [NWConnection] = []
    private let afterWelcome: [Frame]
    private let drip: Bool

    init(autoReplyPing: Bool, afterWelcome: [Frame] = [], drip: Bool = false) throws {
        self.afterWelcome = afterWelcome
        self.drip = drip
        let webSocket = NWProtocolWebSocket.Options()
        webSocket.autoReplyPing = autoReplyPing
        webSocket.setClientRequestHandler(DispatchQueue(label: "data-server-upgrade")) { subprotocols, _ in
            .init(status: .accept, subprotocol: subprotocols.first)
        }
        let parameters = NWParameters.tcp
        parameters.defaultProtocolStack.applicationProtocols.insert(webSocket, at: 0)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [self] connection in
            lock.withLock { accepted.append(connection) }
            connection.start(queue: queue)
            receive(on: connection, welcomed: false)
        }
        listener.start(queue: queue)
        while (listener.port?.rawValue ?? 0) == 0 { try await Task.sleep(for: .milliseconds(10)) }
        return listener.port?.rawValue ?? 0
    }

    private func receive(on connection: NWConnection, welcomed: Bool) {
        connection.receiveMessage { [self] content, context, _, error in
            if error != nil && content == nil { return }
            let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
            let opcode = (metadata as? NWProtocolWebSocket.Metadata)?.opcode
            if opcode == .close { return }
            if opcode == .binary && !welcomed {
                // WELCOME: type, 16-byte token, 3 zero bytes, u32 resume window, u64 nonce (LE).
                let welcome: [UInt8] =
                    [0x81] + Array(repeating: 7, count: 16) + [0, 0, 0] + [0x10, 0x27, 0, 0] + [1, 0, 0, 0, 0, 0, 0, 0]
                send(.binary(welcome), on: connection)
                for frame in afterWelcome { send(frame, on: connection) }
                if drip { dripOn(connection) }
                receive(on: connection, welcomed: true)
                return
            }
            receive(on: connection, welcomed: welcomed)  // pings (unanswered unless automatic), pongs
        }
    }

    private func send(_ frame: Frame, on connection: NWConnection) {
        let (content, metadata): (Data, NWProtocolWebSocket.Metadata) =
            switch frame {
            case .ping: (Data(), NWProtocolWebSocket.Metadata(opcode: .ping))
            case .binary(let bytes): (Data(bytes), NWProtocolWebSocket.Metadata(opcode: .binary))
            }
        connection.send(
            content: content, contentContext: .init(identifier: "frame", metadata: [metadata]), isComplete: true,
            completion: .idempotent)
    }

    private func dripOn(_ connection: NWConnection) {
        queue.asyncAfter(deadline: .now() + 0.05) { [self] in
            guard connection.state == .ready else { return }
            send(.binary([0x2E]), on: connection)
            dripOn(connection)
        }
    }

    func stop() {
        listener.cancel()
        for connection in lock.withLock({ accepted }) { connection.cancel() }
    }
}

/// Any 22-character base64url string decodes to a 16-byte ticket.
private let ticket = "AAAAAAAAAAAAAAAAAAAAAA"

@Test func controlKeepaliveEndsAConnectionWhosePingsGoUnanswered() async throws {
    let server = try WelcomeServer(autoReplyPing: false)
    let port = try await server.start()
    defer { server.stop() }
    let client = try await ControlClient.connect(
        to: try ServerEndpoint("ws://127.0.0.1:\(port)"), timeout: .seconds(5), keepalive: fast)
    let start = ContinuousClock.now
    // A call the server never answers: it fails when the keepalive gives up, not after 15 s.
    await #expect(throws: ConnectionClosed.self) { _ = try await client.call("session.list") }
    #expect(ContinuousClock.now - start < .seconds(3))
    #expect(await client.isClosed)
    // Ended without a close frame, so the server would keep the client for a token reconnect.
    try await Task.sleep(for: .milliseconds(300))
    #expect(server.closeCodes.isEmpty)
}

@Test func controlKeepaliveKeepsAnAnsweringConnection() async throws {
    let server = try WelcomeServer(autoReplyPing: true)
    let port = try await server.start()
    defer { server.stop() }
    let client = try await ControlClient.connect(
        to: try ServerEndpoint("ws://127.0.0.1:\(port)"), timeout: .seconds(5),
        keepalive: Keepalive(interval: .milliseconds(100), timeout: .milliseconds(500)))
    try await Task.sleep(for: .milliseconds(1200))  // several pings
    #expect(await client.isClosed == false)
    await client.close()
}

@Test func controlMeasuresRoundTrip() async throws {
    let server = try WelcomeServer(autoReplyPing: true)
    let port = try await server.start()
    defer { server.stop() }
    let client = try await ControlClient.connect(
        to: try ServerEndpoint("ws://127.0.0.1:\(port)"), timeout: .seconds(5), keepalive: nil)
    #expect(await client.lastRoundTrip == nil)
    let measured = try #require(await client.measureRoundTrip())
    #expect(measured < .seconds(1))
    #expect(await client.lastRoundTrip == measured)
    await client.close()
    #expect(await client.measureRoundTrip() == nil)
}

@Test func dataPingsAreNotStreamBytes() async throws {
    let server = try DataServer(
        autoReplyPing: true, afterWelcome: [.ping, .binary(Array("abc".utf8)), .ping, .ping, .binary(Array("de".utf8))])
    let port = try await server.start()
    defer { server.stop() }
    let data = DataClient(endpoint: try ServerEndpoint("ws://127.0.0.1:\(port)"), keepalive: fast)
    try await data.open(ticket: ticket)
    #expect(try await data.receive() == Array("abc".utf8))
    #expect(try await data.receive() == Array("de".utf8))
    #expect(await data.received == 5)
    // Our own pings, answered, count nothing either. A receive stays pending meanwhile: the
    // keepalive needs a running receive loop (Network.framework only reads frames for one).
    let reader = Task { try await data.receive() }
    try await Task.sleep(for: .milliseconds(1000))
    #expect(await data.received == 5)
    #expect(await data.lastClose == nil)
    await data.close()
    #expect(try await reader.value == nil)
}

@Test func dataKeepaliveGivesNoVerdictWithoutAReader() async throws {
    let server = try DataServer(autoReplyPing: false)
    let port = try await server.start()
    defer { server.stop() }
    let data = DataClient(endpoint: try ServerEndpoint("ws://127.0.0.1:\(port)"), keepalive: fast)
    try await data.open(ticket: ticket)
    try await Task.sleep(for: .milliseconds(1000))  // pings go out, nobody reads: no pong can be seen
    #expect(await data.lastClose == nil)
    let start = ContinuousClock.now
    #expect(try await data.receive() == nil)  // with a reader, the missing pong does end it
    #expect(ContinuousClock.now - start < .seconds(3))
}

@Test func dataKeepaliveTakesAnyFrameAsProofOfLife() async throws {
    // A busy terminal on a slow link: pongs never make it in time, but data keeps coming.
    let server = try DataServer(autoReplyPing: false, drip: true)
    let port = try await server.start()
    defer { server.stop() }
    let data = DataClient(endpoint: try ServerEndpoint("ws://127.0.0.1:\(port)"), keepalive: fast)
    try await data.open(ticket: ticket)
    let deadline = ContinuousClock.now + .milliseconds(1500)
    while ContinuousClock.now < deadline {
        #expect(try await data.receive() != nil)
    }
    #expect(await data.lastClose == nil)
    await data.close()
}

@Test func dataKeepaliveEndsAConnectionWhosePingsGoUnanswered() async throws {
    let server = try DataServer(autoReplyPing: false)
    let port = try await server.start()
    defer { server.stop() }
    let data = DataClient(endpoint: try ServerEndpoint("ws://127.0.0.1:\(port)"), keepalive: fast)
    try await data.open(ticket: ticket)
    let start = ContinuousClock.now
    #expect(try await data.receive() == nil)
    #expect(ContinuousClock.now - start < .seconds(3))
    let close = try #require(await data.lastClose)
    #expect(close.code == 0)  // like a network failure: BlockSession retries
}
