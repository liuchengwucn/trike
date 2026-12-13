import Foundation
import Network
import Testing
import TrikeProtocol

@testable import TrikeClient

/// A bytes.v1 server on 127.0.0.1, like Rex sending a download: answers the HELLO with a WELCOME,
/// then sends `messages`, an empty message (its end of direction) and a close frame with 1000, all
/// at once, then ends its side of the TCP connection (a FIN behind the close frame), as Rex does.
/// Never a cancel() on a timer: that could throw away frames still queued for a client that is slow
/// to read (it made this test flaky under load).
private final class DownloadServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "download-server")
    private let lock = NSLock()
    private var accepted: [NWConnection] = []
    private var dropped = false
    private let messages: [Data]

    init(messages: [Data]) throws {
        self.messages = messages
        let webSocket = NWProtocolWebSocket.Options()
        webSocket.autoReplyPing = true
        webSocket.setClientRequestHandler(DispatchQueue(label: "download-server-upgrade")) { subprotocols, _ in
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
            connection.receiveMessage { [self] content, _, _, _ in
                guard content != nil else { return }
                // WELCOME: type, 16-byte token, 3 zero bytes, u32 resume window, u64 nonce (LE).
                let welcome: [UInt8] =
                    [0x81] + Array(repeating: 7, count: 16) + [0, 0, 0] + [0x10, 0x27, 0, 0] + [1, 0, 0, 0, 0, 0, 0, 0]
                send(Data(welcome), opcode: .binary, on: connection)
                for message in messages { send(message, opcode: .binary, on: connection) }
                send(Data(), opcode: .binary, on: connection)
                send(Data(), opcode: .close, on: connection)
                // Then the FIN, in order after every frame.
                connection.send(
                    content: nil, contentContext: .finalMessage, isComplete: true,
                    completion: .contentProcessed { [self] _ in lock.withLock { dropped = true } })
            }
        }
        listener.start(queue: queue)
        while (listener.port?.rawValue ?? 0) == 0 { try await Task.sleep(for: .milliseconds(10)) }
        return listener.port?.rawValue ?? 0
    }

    private func send(_ content: Data, opcode: NWProtocolWebSocket.Opcode, on connection: NWConnection) {
        let metadata = NWProtocolWebSocket.Metadata(opcode: opcode)
        if opcode == .close { metadata.closeCode = .protocolCode(.normalClosure) }
        connection.send(
            content: content, contentContext: .init(identifier: "frame", metadata: [metadata]), isComplete: true,
            completion: .idempotent)
    }

    /// Waits until the server has handed everything, the FIN included, to the stack, polling up to
    /// `deadline`. True if it has.
    func waitForDrop(deadline: Duration) async throws -> Bool {
        let end = ContinuousClock.now + deadline
        while ContinuousClock.now < end {
            if lock.withLock({ dropped }) { return true }
            try await Task.sleep(for: .milliseconds(10))
        }
        return lock.withLock { dropped }
    }

    func stop() {
        listener.cancel()
        for connection in lock.withLock({ accepted }) { connection.cancel() }
    }
}

private let ticket = "AAAAAAAAAAAAAAAAAAAAAA"

/// The whole download is sent and the server has dropped the connection before the client reads
/// (more than the inbox holds, so its reader pauses too): Network.framework hands the buffered
/// empty message over with ENOTCONN and no content. It is still the end of the data, and the 1000
/// after it is still read.
@Test func bytesClientReadsADownloadBufferedBeforeTheClose() async throws {
    let messages = (0..<48).map { Data(repeating: UInt8($0), count: 32 * 1024) }
    let server = try DownloadServer(messages: messages)
    let port = try await server.start()
    defer { server.stop() }
    let client = BytesClient(endpoint: try ServerEndpoint("ws://127.0.0.1:\(port)"))
    try await client.open(ticket: ticket)
    // The server may have closed already (with 1000): our end then fails, and the data is still in.
    try? await client.finish()
    // The server has sent everything and ended its side before the first read.
    #expect(try await server.waitForDrop(deadline: .seconds(10)))
    var received: [Data] = []
    while let data = try await client.receive() { received.append(data) }
    #expect(received == messages)
    #expect(await client.waitForClose(timeout: .seconds(5)) == 1000)
}

@Test func bytesClientReadsADownloadAsItArrives() async throws {
    let messages = [Data("hel".utf8), Data("lo".utf8)]
    let server = try DownloadServer(messages: messages)
    let port = try await server.start()
    defer { server.stop() }
    let client = BytesClient(endpoint: try ServerEndpoint("ws://127.0.0.1:\(port)"))
    try await client.open(ticket: ticket)
    // The server may have closed already (with 1000): our end then fails, and the data is still in.
    try? await client.finish()
    var received: [Data] = []
    while let data = try await client.receive() { received.append(data) }
    #expect(received == messages)
    #expect(try await client.receive() == nil)
    #expect(await client.waitForClose(timeout: .seconds(5)) == 1000)
}
