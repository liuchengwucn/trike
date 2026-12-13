import Foundation
import Network
import Testing

@testable import TrikeClient
import TrikeProtocol
@testable import TrikeSession

/// `Tunnel` against a fake Rex (control requests answered by a script, bytes streams the test
/// drives by hand) and a real listener on 127.0.0.1, reached with real local connections.
@Suite(.serialized)
struct TunnelTests {
    // MARK: block and connections

    @Test func startAttachesAndCreatesADetachedDialBlock() async throws {
        let rex = FakeRex()
        let tunnel = rex.tunnel(port: 8765)
        let local = try await tunnel.start()
        #expect(local > 0)
        let creates = rex.payloads("session.new_block")
        try #require(creates.count == 1)
        let create = creates[0]
        #expect(create["session_id"]?.stringValue == testSession)
        #expect(create["flavor"]?.stringValue == "com.superlogical.tunnel.dial")
        #expect(create["label"]?.stringValue == "trike-forward-8765")
        #expect(create["options"]?["host"]?.stringValue == "127.0.0.1")
        #expect(create["options"]?["port"]?.intValue == 8765)
        #expect(create["options"]?["client_address"]?.stringValue == "127.0.0.1:\(local)")
        // Never placed in a window: no layout, window or anchor.
        #expect(create["window_id"] == nil && create["anchor_id"] == nil && create["layout"] == nil)
        let methods = rex.methods
        #expect(methods.firstIndex(of: "session.attach")! < methods.firstIndex(of: "session.new_block")!)
        #expect(await tunnel.blockID == "block:tunnel-1")
        await tunnel.stop()
    }

    @Test func eachConnectionGetsItsOwnStreamWithAUniqueRef() async throws {
        let rex = FakeRex()
        let tunnel = rex.tunnel(port: 3000)
        let port = try await tunnel.start()
        var clients: [LoopbackClient] = []
        for _ in 0..<3 { clients.append(try await LoopbackClient.connect(port: port)) }
        #expect(await eventually { rex.streams.count == 3 })
        let refs = rex.payloads("data.connect").compactMap { $0["data_ref_id"]?.stringValue }
        #expect(refs.count == 3)
        #expect(Set(refs).count == 3)
        #expect(refs.allSatisfy { $0.hasPrefix("conn:") && $0 == $0.lowercased() })
        let connects = rex.payloads("data.connect")
        #expect(connects.allSatisfy { $0["block_id"]?.stringValue == "block:tunnel-1" })
        #expect(connects.allSatisfy { $0["subprotocol"]?.stringValue == "rex.data.bytes.v1" })
        // One ticket per stream, each used once.
        #expect(Set(rex.streams.compactMap(\.ticket)).count == 3)
        #expect(await tunnel.connectionCount == 3)
        for client in clients { client.cancel() }
        await tunnel.stop()
    }

    @Test func bytesFlowBothWaysWithHalfClose() async throws {
        let rex = FakeRex()
        let tunnel = rex.tunnel(port: 3000)
        let port = try await tunnel.start()
        let client = try await LoopbackClient.connect(port: port)
        #expect(await eventually { rex.streams.count == 1 })
        let stream = rex.streams[0]

        // Up: the local bytes reach the stream; the local EOF finishes our direction.
        try await client.send(Data("GET / HTTP/1.0\r\n\r\n".utf8))
        try await client.finishWriting()
        #expect(await eventually { stream.finished })
        #expect(String(decoding: stream.sent, as: UTF8.self) == "GET / HTTP/1.0\r\n\r\n")

        // Down: a reply bigger than one chunk, then the peer's empty message: the local side reads
        // it all, then EOF (a half-close, not a reset).
        let body = Data((0..<200_000).map { UInt8($0 % 251) })
        stream.deliver(body.prefix(65_536))
        stream.deliver(body.dropFirst(65_536))
        stream.finishRemote()
        let received = try await client.readToEnd()
        #expect(received == body)

        // The server's 1000 closes the connection normally.
        stream.close(code: 1000)
        #expect(await eventually { await tunnel.connectionCount == 0 })
        #expect(!stream.cancelled || stream.closeCodeValue == 1000)
        await tunnel.stop()
    }

    @Test func aCloseOtherThan1000ResetsTheLocalConnection() async throws {
        let rex = FakeRex()
        let tunnel = rex.tunnel(port: 4000)
        let port = try await tunnel.start()
        let client = try await LoopbackClient.connect(port: port)
        #expect(await eventually { rex.streams.count == 1 })
        try await client.send(Data("hello".utf8))
        // Nothing listens on the target port: Rex closes with 1001.
        rex.streams[0].close(code: 1001)
        let outcome = await client.readOutcome()
        #expect(outcome.data.isEmpty)
        #expect(outcome.failed)  // a reset, not an orderly EOF
        #expect(await eventually { await tunnel.connectionCount == 0 })
        await tunnel.stop()
    }

    @Test func stopClosesTheBlockAndTheConnections() async throws {
        let rex = FakeRex()
        let tunnel = rex.tunnel(port: 5173)
        let port = try await tunnel.start()
        let client = try await LoopbackClient.connect(port: port)
        #expect(await eventually { rex.streams.count == 1 })
        await tunnel.stop()
        let closes = rex.payloads("block.close")
        try #require(closes.count == 1)
        #expect(closes[0]["block_id"]?.stringValue == "block:tunnel-1")
        #expect(closes[0]["session_id"]?.stringValue == testSession)
        #expect(closes[0]["undoable"] == .bool(false))
        #expect(rex.streams[0].cancelled)
        let outcome = await client.readOutcome()
        #expect(outcome.data.isEmpty)
        #expect(await tunnel.connectionCount == 0)
        #expect(await tunnel.state == .stopped)
        // Nothing listens any more.
        await #expect(throws: (any Error).self) { _ = try await LoopbackClient.connect(port: port, timeout: .seconds(2)) }
    }

    @Test func startSweepsOrphanedTunnelBlocksOnly() async throws {
        let rex = FakeRex(listedBlocks: [
            ["block_id": "block:orphan", "flavor": "com.superlogical.tunnel.dial", "label": "trike-forward-3000"],
            [
                "block_id": "block:owned", "flavor": "com.superlogical.tunnel.dial", "label": "trike-forward-3001",
                "owner": "client:other",
            ],
            ["block_id": "block:theirs", "flavor": "com.superlogical.tunnel.dial", "label": "ssh-agent"],
            ["block_id": "block:shell", "flavor": "com.superlogical.terminal.shell", "label": "trike-forward-x"],
        ])
        let tunnel = rex.tunnel(port: 3000)
        _ = try await tunnel.start()
        #expect(rex.payloads("block.close").compactMap { $0["block_id"]?.stringValue } == ["block:orphan"])
        await tunnel.stop()
    }

    // MARK: owner loss

    @Test func aNewClientMakesTheBlockAgainOnce() async throws {
        let rex = FakeRex()
        let tunnel = rex.tunnel(port: 3000)
        let port = try await tunnel.start()
        // The control connection is replaced by a new client: the block lost its owner.
        await rex.controls.abandonCurrent()
        let client = try await LoopbackClient.connect(port: port)
        #expect(await eventually { rex.streams.count == 1 })
        #expect(rex.payloads("session.new_block").count == 2)
        #expect(rex.payloads("session.attach").count == 2)  // the new connection is attached too
        #expect(rex.payloads("block.close").compactMap { $0["block_id"]?.stringValue } == ["block:tunnel-1"])
        #expect(rex.payloads("data.connect").last?["block_id"]?.stringValue == "block:tunnel-2")
        // Later connections use the new block as it is.
        let second = try await LoopbackClient.connect(port: port)
        #expect(await eventually { rex.streams.count == 2 })
        #expect(rex.payloads("session.new_block").count == 2)
        client.cancel()
        second.cancel()
        await tunnel.stop()
    }

    @Test func aRefusedDataConnectMakesTheBlockAgainOnce() async throws {
        let rex = FakeRex(refuseConnects: ["block:tunnel-1"])
        let tunnel = rex.tunnel(port: 3000)
        let port = try await tunnel.start()
        let client = try await LoopbackClient.connect(port: port)
        #expect(await eventually { rex.streams.count == 1 })
        #expect(rex.payloads("session.new_block").count == 2)
        #expect(rex.payloads("data.connect").map { $0["block_id"]?.stringValue } == ["block:tunnel-1", "block:tunnel-2"])
        client.cancel()
        await tunnel.stop()
    }

    @Test func aBlockRefusedAgainIsNotMadeAThirdTime() async throws {
        let rex = FakeRex(refuseConnects: ["block:tunnel-1", "block:tunnel-2", "block:tunnel-3"])
        let tunnel = rex.tunnel(port: 3000)
        let port = try await tunnel.start()
        let client = try await LoopbackClient.connect(port: port)
        let outcome = await client.readOutcome()
        #expect(outcome.data.isEmpty)
        #expect(rex.payloads("session.new_block").count == 2)
        #expect(rex.streams.isEmpty)
        await tunnel.stop()
    }

    @Test func aStreamRefusedWith4006BeforeAnyBytesGoesOnOverANewBlock() async throws {
        let rex = FakeRex()
        let tunnel = rex.tunnel(port: 3000)
        let port = try await tunnel.start()
        let client = try await LoopbackClient.connect(port: port)
        #expect(await eventually { rex.streams.count == 1 })
        // Refused before the client sent anything: the same connection gets a stream on a new block.
        rex.streams[0].close(code: 4006)
        #expect(await eventually { rex.streams.count == 2 })
        #expect(rex.payloads("session.new_block").count == 2)
        #expect(rex.payloads("data.connect").last?["block_id"]?.stringValue == "block:tunnel-2")
        let stream = rex.streams[1]
        try await client.send(Data("ping".utf8))
        #expect(await eventually { stream.sent == Data("ping".utf8) })
        stream.deliver(Data("pong".utf8))
        stream.finishRemote()
        let outcome = await client.readOutcome()
        #expect(outcome.data == Data("pong".utf8))
        #expect(outcome.eof && !outcome.failed)
        stream.close(code: 1000)
        await tunnel.stop()
    }

    @Test func aStreamRefusedAfterBytesResetsAndTheNextConnectionMakesTheBlockAgain() async throws {
        let rex = FakeRex()
        let tunnel = rex.tunnel(port: 3000)
        let port = try await tunnel.start()
        let first = try await LoopbackClient.connect(port: port)
        #expect(await eventually { rex.streams.count == 1 })
        try await first.send(Data("GET /".utf8))
        #expect(await eventually { !rex.streams[0].sent.isEmpty })
        rex.streams[0].close(code: 4006)
        let outcome = await first.readOutcome()
        #expect(outcome.failed)
        #expect(await eventually { await tunnel.connectionCount == 0 })
        #expect(rex.streams.count == 1)  // not retried: the bytes went to the refused stream
        let second = try await LoopbackClient.connect(port: port)
        #expect(await eventually { rex.streams.count == 2 })
        #expect(rex.payloads("session.new_block").count == 2)
        #expect(rex.payloads("data.connect").last?["block_id"]?.stringValue == "block:tunnel-2")
        second.cancel()
        await tunnel.stop()
    }

    @Test func remakingTheBlockHasABudget() async throws {
        // Every block refuses: each connection would make one again.
        let rex = FakeRex(refuseConnects: Set((1...10).map { "block:tunnel-\($0)" }))
        let tunnel = rex.tunnel(port: 3000)
        let port = try await tunnel.start()
        for _ in 0..<5 {
            let client = try await LoopbackClient.connect(port: port)
            _ = await client.readOutcome()
        }
        // The first block plus at most `maxRecreations` more within the minute.
        #expect(rex.payloads("session.new_block").count == 1 + Tunnel.maxRecreations)
        await tunnel.stop()
    }

    @Test func aDataConnectErrorThatIsNotAnOwnerLossMakesNoBlock() async throws {
        let rex = FakeRex(refuseConnects: ["block:tunnel-1"], refusalCode: "conflict")
        let tunnel = rex.tunnel(port: 3000)
        let port = try await tunnel.start()
        let client = try await LoopbackClient.connect(port: port)
        _ = await client.readOutcome()
        #expect(rex.payloads("session.new_block").count == 1)
        await tunnel.stop()
    }

    @Test func stopIsBoundedWhenAConnectionHangs() async throws {
        let rex = FakeRex(hangConnects: true)
        let tunnel = rex.tunnel(port: 3000)
        let port = try await tunnel.start()
        let client = try await LoopbackClient.connect(port: port)
        #expect(await eventually { rex.payloads("data.connect").count == 1 })
        let began = ContinuousClock.now
        await tunnel.stop()
        #expect(ContinuousClock.now - began < .seconds(3))
        #expect(rex.payloads("block.close").count == 1)
        client.cancel()
    }

    // MARK: ports

    @Test func portsParseTCPEntriesWithTheirProcess() {
        let result: JSONValue = [
            "status": "ok",
            "ports": [
                ["port": 5173, "address": "::1", "protocol": "tcp", "pid": 10],
                ["port": 8765, "address": "127.0.0.1", "protocol": "tcp", "pid": 11],
                ["port": 9000, "address": "0.0.0.0", "protocol": "udp", "pid": 11],
                ["port": 9229, "address": "192.168.1.5", "protocol": "tcp"],
            ],
            "processes": [
                ["pid": 10, "name": "node", "argv0": "node", "script": "/Users/me/app/node_modules/.bin/vite"],
                ["pid": 11, "name": "Python", "argv0": "/opt/homebrew/bin/python3"],
            ],
        ]
        #expect(
            PortInfo.parse(result) == [
                PortInfo(port: 5173, address: "::1", process: "vite"),
                PortInfo(port: 8765, address: "127.0.0.1", process: "python3"),
                PortInfo(port: 9229, address: "192.168.1.5", process: nil),
            ])
        #expect(PortInfo.label(["argv0": "-zsh", "name": "zsh"]) == "zsh")
    }

    @Test func forwardablePortsMergeBlocksAndPickTheDialAddress() {
        let merged = PortInfo.forwardable([
            [
                PortInfo(port: 5173, address: "::1", process: "vite"),
                PortInfo(port: 9229, address: "192.168.1.5", process: "node"),
            ],
            [
                PortInfo(port: 3000, address: "::", process: "node"),
                PortInfo(port: 8765, address: "127.0.0.1", process: "python3"),
                PortInfo(port: 8765, address: "::1", process: "python3"),
            ],
            [PortInfo(port: 3000, address: "0.0.0.0", process: nil)],
        ])
        #expect(
            merged == [
                ForwardablePort(port: 3000, targetHost: "127.0.0.1", process: "node"),
                ForwardablePort(port: 5173, targetHost: "::1", process: "vite"),
                ForwardablePort(port: 8765, targetHost: "127.0.0.1", process: "python3"),
            ])
    }

    @Test func watchedPortsFollowFetchesAndEventsWithSeqRules() {
        var model = DirectoryModel()
        _ = model.finishSessions(["sessions": [["session_id": .string(testSession), "label": "s"]]], seq: 1)
        _ = model.finishLayout(
            sessionID: testSession,
            view: ["revision": 1, "windows": [["window_id": "w", "layers": [["blocks": [["block_id": "block:a"]]]]]]],
            blocks: ["blocks": [["block_id": "block:a", "creator_name": "com.superlogical.terminal"]]], seq: 1)
        #expect(model.watchPorts(["block:a"]) == ["block:a"])
        model.beginFetch(.ports("block:a"))
        // An event while the fetch is in flight is held, and applied after it if newer.
        _ = model.apply(event: portsEvent(seq: 1, port: 3000))
        _ = model.finishPorts(blockID: "block:a", result: ["ports": [["port": 8765, "address": "127.0.0.1"]]], seq: 0)
        #expect(model.ports(of: "block:a")?.map(\.port) == [3000])
        _ = model.apply(event: portsEvent(seq: 2, port: 5173))
        #expect(model.ports(of: "block:a")?.map(\.port) == [5173])
        // No longer watched: dropped, and events are ignored.
        #expect(model.watchPorts([]).isEmpty)
        _ = model.apply(event: portsEvent(seq: 3, port: 4000))
        #expect(model.ports(of: "block:a") == nil)
    }

    private func portsEvent(seq: Int, port: Int) -> JSONValue {
        [
            "type": "event", "seq": .int(seq),
            "payload": [
                "type": "session_event",
                "payload": [
                    "session_id": .string(testSession),
                    "event": [
                        "type": "block_event",
                        "payload": [
                            "block_id": "block:a", "name": "ports_changed",
                            "payload": ["status": "ok", "ports": [["port": .int(port), "address": "127.0.0.1"]]],
                        ],
                    ],
                ],
            ],
        ]
    }
}

// MARK: - fakes

/// A Rex server for tunnels: blocks are `block:tunnel-<n>`, each connection's client is
/// `client:<n>`; `data.connect` on a block in `refuseConnects` fails with `not_found`. Records
/// every request's payload, and the streams opened.
private final class FakeRex: @unchecked Sendable {
    fileprivate let lock = NSLock()
    fileprivate var requests: [(method: String, payload: JSONValue)] = []
    private var made: [PipeStream] = []
    private var blocks = 0
    private var tickets = 0
    let controls: FakeControls

    init(
        listedBlocks: [JSONValue] = [], refuseConnects: Set<String> = [], refusalCode: String = "not_found",
        hangConnects: Bool = false
    ) {
        let box = Box()
        controls = FakeControls(clientID: { "client:\($0)" }) {
            FakeControl(recorder: Recorder()) { method, payload in
                if hangConnects, method == "data.connect" {
                    box.rex?.lock.withLock { box.rex?.requests.append((method, payload)) }
                    try await Task.sleep(for: .seconds(30))
                }
                return try box.rex!.answer(
                    method, payload, listed: listedBlocks, refuse: refuseConnects, code: refusalCode)
            }
        }
        box.rex = self
    }

    private final class Box: @unchecked Sendable { weak var rex: FakeRex? }

    func tunnel(port: Int) -> Tunnel {
        let endpoint = try! ServerEndpoint("ws://127.0.0.1:7297")
        return Tunnel(
            sessionID: testSession, targetPort: port, controls: controls, endpoint: { endpoint }, localPort: 0,
            targetHost: "127.0.0.1",
            makeStream: { _ in
                let stream = PipeStream()
                self.lock.withLock { self.made.append(stream) }
                return stream
            }, closeTimeout: .seconds(2))
    }

    private func answer(
        _ method: String, _ payload: JSONValue, listed: [JSONValue], refuse: Set<String>, code: String
    ) throws -> JSONValue {
        lock.withLock { requests.append((method, payload)) }
        switch method {
        case "session.attach":
            return ["view": [:]]
        case "session.new_block":
            let id = lock.withLock {
                blocks += 1
                return "block:tunnel-\(blocks)"
            }
            return ["block_id": .string(id), "revision": 1]
        case "session.list_blocks":
            return ["blocks": .array(listed)]
        case "data.connect":
            if let block = payload["block_id"]?.stringValue, refuse.contains(block) {
                throw RexError(method: method, error: ["code": .string(code), "message": "refused"])
            }
            let ticket = lock.withLock {
                tickets += 1
                return "ticket-\(tickets)"
            }
            return ["ticket": .string(ticket), "expires_in_ms": 60000]
        default:
            return [:]
        }
    }

    var methods: [String] { lock.withLock { requests.map(\.method) } }
    func payloads(_ method: String) -> [JSONValue] { lock.withLock { requests.filter { $0.method == method }.map(\.payload) } }
    /// The streams that were opened (a ticket presented), in order.
    var streams: [PipeStream] { lock.withLock { made.filter { $0.ticket != nil } } }
}

/// A bytes stream the test drives: what the tunnel sends is collected, what the test delivers is
/// received, and the test closes the connection with a code.
private final class PipeStream: BytesStream, @unchecked Sendable {
    private let lock = NSLock()
    private var openedTicket: String?
    private var sentData = Data()
    private var finishedUp = false
    private var incoming: [Data] = []
    private var remoteDone = false
    private var code: Int?
    private var isCancelled = false
    private var receivers: [CheckedContinuation<Data?, Never>] = []
    private var closeWaiters: [CheckedContinuation<Int, Never>] = []

    var ticket: String? { lock.withLock { openedTicket } }
    var sent: Data { lock.withLock { sentData } }
    var finished: Bool { lock.withLock { finishedUp } }
    var cancelled: Bool { lock.withLock { isCancelled } }
    var closeCodeValue: Int? { lock.withLock { code } }

    func open(ticket: String) async throws {
        lock.withLock { openedTicket = ticket }
    }

    func send(_ data: Data) async throws {
        try lock.withLock {
            if let code { throw ConnectionClosed(code: code, reason: nil, underlying: "fake") }
            if isCancelled { throw CancellationError() }
            sentData.append(data)
        }
    }

    func finish() async throws {
        try lock.withLock {
            if let code { throw ConnectionClosed(code: code, reason: nil, underlying: "fake") }
            finishedUp = true
        }
    }

    func receive() async throws -> Data? {
        await withCheckedContinuation { continuation in
            let ready: Data?? = lock.withLock {
                if !incoming.isEmpty { return .some(incoming.removeFirst()) }
                if remoteDone || code != nil || isCancelled { return .some(nil) }
                receivers.append(continuation)
                return .none
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }

    func waitForClose(timeout: Duration) async -> Int {
        await withCheckedContinuation { continuation in
            let ready: Int? = lock.withLock {
                if let code { return code }
                if isCancelled { return 0 }
                closeWaiters.append(continuation)
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }

    func closeCode() async -> Int? { lock.withLock { code } }

    func cancel() {
        let (receivers, waiters) = lock.withLock {
            isCancelled = true
            defer {
                self.receivers = []
                closeWaiters = []
            }
            return (self.receivers, closeWaiters)
        }
        for receiver in receivers { receiver.resume(returning: nil) }
        for waiter in waiters { waiter.resume(returning: code ?? 0) }
    }

    // The test's side.

    func deliver(_ data: Data) {
        let receiver = lock.withLock { () -> CheckedContinuation<Data?, Never>? in
            if receivers.isEmpty {
                incoming.append(Data(data))
                return nil
            }
            return receivers.removeFirst()
        }
        receiver?.resume(returning: Data(data))
    }

    /// The peer's empty message.
    func finishRemote() {
        let receivers = lock.withLock {
            remoteDone = true
            defer { self.receivers = [] }
            return self.receivers
        }
        for receiver in receivers { receiver.resume(returning: nil) }
    }

    func close(code: Int) {
        let (receivers, waiters) = lock.withLock {
            self.code = code
            defer {
                self.receivers = []
                closeWaiters = []
            }
            return (self.receivers, closeWaiters)
        }
        for receiver in receivers { receiver.resume(returning: nil) }
        for waiter in waiters { waiter.resume(returning: code) }
    }
}

/// A local TCP client of the tunnel's listener.
private final class LoopbackClient: Sendable {
    private let connection: NWConnection
    private static let queue = DispatchQueue(label: "trike.tests.loopback")

    private init(_ connection: NWConnection) { self.connection = connection }

    static func connect(port: Int, timeout: Duration = .seconds(5)) async throws -> LoopbackClient {
        let connection = NWConnection(
            host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: UInt16(port))!, using: .tcp)
        let once = Once()
        // The handler and the timer act only until the connection is ready: once both sides have
        // finished, Network.framework moves a connected client to .failed (ENETDOWN), and a
        // cancel then would throw away an EOF the test has not read yet.
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            @Sendable func fail(_ error: any Error) {
                guard once.claim() else { return }
                connection.cancel()
                continuation.resume(throwing: error)
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if once.claim() { continuation.resume() }
                case .failed(let error), .waiting(let error): fail(error)
                case .cancelled: fail(CancellationError())
                default: break
                }
            }
            connection.start(queue: queue)
            Task {
                try? await Task.sleep(for: timeout)
                fail(CancellationError())
            }
        }
        return LoopbackClient(connection)
    }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(
                content: data,
                completion: .contentProcessed { error in
                    if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                })
        }
    }

    func finishWriting() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(
                content: nil, contentContext: .finalMessage, isComplete: true,
                completion: .contentProcessed { error in
                    if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                })
        }
    }

    struct Outcome {
        var data = Data()
        var eof = false
        var failed = false
    }

    /// Reads until EOF or an error (at most 5 s).
    func readOutcome() async -> Outcome {
        var outcome = Outcome()
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            let (data, complete, error) = await receiveOnce()
            if let data { outcome.data.append(data) }
            if error != nil {
                outcome.failed = true
                return outcome
            }
            if complete {
                outcome.eof = true
                return outcome
            }
        }
        return outcome
    }

    /// Everything until EOF; throws if the connection failed instead.
    func readToEnd() async throws -> Data {
        let outcome = await readOutcome()
        guard outcome.eof, !outcome.failed else { throw ConnectionClosed(code: 0, reason: nil, underlying: "reset") }
        return outcome.data
    }

    private func receiveOnce() async -> (Data?, Bool, NWError?) {
        await withCheckedContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, complete, error in
                continuation.resume(returning: (data, complete, error))
            }
        }
    }

    func cancel() { connection.cancel() }
}

private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func claim() -> Bool {
        lock.withLock {
            defer { done = true }
            return !done
        }
    }
}
