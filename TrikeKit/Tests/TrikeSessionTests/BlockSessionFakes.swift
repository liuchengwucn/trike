import Foundation
import TrikeClient
import TrikeProtocol
@testable import TrikeSession

let testSession = "session:s"
let testBlock = "block:b"
let testNonce: UInt64 = 42

/// A Rex message as it appears in the stream.
func rexMessage(_ json: String) -> [UInt8] { Array("\u{1B}_rex1;\(testNonce);\(json)\u{1B}\\".utf8) }
/// A close code RESUME cannot continue (1012, service restart): the stream ending with it starts
/// over from scratch with the backoff, as every drop did before RESUME.
let notResumable = 1012
let snapshotAndResize = Array("GHOSTSNP-snapshot".utf8) + rexMessage(#"{"type":"resize","cols":50,"rows":20}"#)

/// Lets a test hold `terminal.format` until it releases it.
actor Gate {
    private var closed: Bool
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(closed: Bool) { self.closed = closed }

    func wait() async {
        guard closed else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        closed = false
        for waiter in waiters { waiter.resume() }
        waiters = []
    }
}

/// A server for one terminal block: 120x40 on the Mac, seed "SEED". `tickets` numbers the data
/// tickets across connections; `before` runs first for every request (to hold or fail one).
/// The owner `terminal.size` reports (the Mac's client until a test changes it; nil = nobody).
final class SizeOwner: @unchecked Sendable {
    private let lock = NSLock()
    private var current: String? = "client:mac"
    var value: String? {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }
}

func blockServer(
    recorder: Recorder, tickets: Recorder = Recorder(), formatGate: Gate = Gate(closed: false),
    ownerAfterDisown: String? = nil, sizeOwner: SizeOwner = SizeOwner(), seed: String = "SEED",
    seedPages: SeedPages? = nil, before: @escaping @Sendable (String) async throws -> Void = { _ in }
) -> FakeControl {
    FakeControl(recorder: recorder) { method, payload in
        try await before(method)
        switch method {
        case "session.attach":
            return ["client_id": "client:me", "view": [:]]
        case "data.connect":
            tickets.append("t")
            return ["ticket": .string("ticket-\(tickets.entries.count)")]
        case "com.superlogical.terminal.size":
            return [
                "columns": 120, "rows": 40, "cell_width_px": 14, "cell_height_px": 28,
                "owner": sizeOwner.value.map { .string($0) } ?? .null,
            ]
        case "session.disown_block":
            var entry: [String: JSONValue] = ["block_id": .string(testBlock)]
            if let ownerAfterDisown { entry["owner"] = .string(ownerAfterDisown) }
            return ["blocks": [.object(entry)]]
        case "com.superlogical.terminal.format":
            await formatGate.wait()
            if let seedPages { return seedPages.format(payload) }
            return ["content": .string(seed)]
        case "com.superlogical.terminal.blob_read":
            guard let seedPages else { return [:] }
            return try seedPages.blobRead(payload)
        default:
            return [:]
        }
    }
}

/// `ControlConnecting` like `Directory`: hands out one connection until it closes or `disconnect()`,
/// then makes a new one, so old and new connections can be told apart.
actor FakeControls: ControlConnecting {
    private let make: @Sendable () -> FakeControl
    private(set) var current: FakeControl?
    private(set) var connects = 0
    private(set) var disconnects = 0

    /// The client ID of connection n (1-based); every connection is "client:me" by default.
    private let clientID: @Sendable (Int) -> String
    private var currentClientID: String?
    /// Connects that fail (offline) before the next one goes through.
    private var connectFailures = 0

    func failNextConnects(_ count: Int) { connectFailures = count }

    init(
        clientID: @escaping @Sendable (Int) -> String = { _ in "client:me" },
        _ make: @escaping @Sendable () -> FakeControl
    ) {
        self.make = make
        self.clientID = clientID
    }

    func connection() async throws -> ControlConnection {
        if let current, !(await current.isClosed) {
            return ControlConnection(transport: current, clientID: currentClientID)
        }
        if connectFailures > 0 {
            connectFailures -= 1
            throw URLError(.notConnectedToInternet)
        }
        let control = make()
        connects += 1
        current = control
        currentClientID = clientID(connects)
        return ControlConnection(transport: control, clientID: currentClientID)
    }

    func existingControl() async -> (any ControlTransport)? {
        guard let current, !(await current.isClosed) else { return nil }
        return current
    }

    /// Forgets the current connection without closing it: the next `connection()` reconnects (same
    /// client by default) while requests still in flight on the old one can fail late.
    func abandonCurrent() { current = nil }

    func disconnect() async {
        disconnects += 1
        let old = current
        current = nil
        await old?.close()
    }

    func disconnect(ifCurrent control: any ControlTransport) async {
        disconnects += 1
        if let current, current === control { self.current = nil }
        await control.close()
    }
}

/// A data stream the test feeds by hand.
actor FakeStream: DataStream {
    nonisolated let nonce = testNonce
    private let recorder: Recorder
    private var queue: [[UInt8]] = []
    private var code: Int?
    private var failure: (any Error)?
    private var waiter: CheckedContinuation<[UInt8]?, any Error>?
    /// Chunks handed to the reader so far.
    private(set) var delivered = 0

    init(recorder: Recorder) { self.recorder = recorder }

    /// The reader has taken `count` chunks and is waiting for more (so it has handled them).
    func hasProcessed(_ count: Int) -> Bool { delivered == count && waiter != nil && queue.isEmpty }

    func push(_ chunk: [UInt8]) {
        if let waiter {
            self.waiter = nil
            delivered += 1
            waiter.resume(returning: chunk)
        } else {
            queue.append(chunk)
        }
    }

    /// The server (or the network) ends the stream with `code`.
    func end(code: Int) {
        guard self.code == nil, failure == nil else { return }
        self.code = code
        waiter?.resume(returning: nil)
        waiter = nil
    }

    /// The next `receive()` throws `error` (after the queued chunks), like a parse error in the client.
    func fail(_ error: any Error) {
        guard code == nil, failure == nil else { return }
        failure = error
        code = 0
        waiter?.resume(throwing: error)
        waiter = nil
    }

    func receive() async throws -> [UInt8]? {
        if !queue.isEmpty {
            delivered += 1
            return queue.removeFirst()
        }
        if let failure { throw failure }
        if code != nil { return nil }
        return try await withCheckedThrowingContinuation { waiter = $0 }
    }

    func close() async {
        recorder.append("data.close")
        if let closeGate { await closeGate.wait() }
        end(code: 1000)
    }

    private var closeGate: Gate?

    /// `close()` waits until the returned gate opens.
    func holdClose() -> Gate {
        let gate = Gate(closed: true)
        closeGate = gate
        return gate
    }

    func closeCode() async -> Int? { code }

    /// RESUME outcomes, in order; when empty, a resume succeeds.
    private var resumeResults: [(any Error)?] = []
    private(set) var resumes = 0

    func failNextResume(with error: any Error) { resumeResults.append(error) }

    func drop() async {
        recorder.append("data.drop")
        end(code: 1001)
    }

    /// After `end(code:)` the reader got nil; a successful resume reopens the fake, so later
    /// `push`es are delivered.
    func resume() async throws {
        recorder.append("data.resume")
        resumes += 1
        if !resumeResults.isEmpty, let error = resumeResults.removeFirst() { throw error }
        code = nil
        failure = nil
    }
}

/// Opens `FakeStream`s; can reject the first HELLO.
actor FakeData: DataConnecting {
    private let recorder: Recorder
    private var rejectNext: UInt8?
    private(set) var streams: [FakeStream] = []

    init(recorder: Recorder, rejectFirst: UInt8? = nil) {
        self.recorder = recorder
        rejectNext = rejectFirst
    }

    func open(ticket: String) async throws -> any DataStream {
        recorder.append("data.open \(ticket)")
        if let code = rejectNext {
            rejectNext = nil
            throw DataRejected(code: code)
        }
        let stream = FakeStream(recorder: recorder)
        streams.append(stream)
        return stream
    }

    var last: FakeStream? { streams.last }
}

@MainActor
final class FakeRenderer: TerminalRenderer {
    private(set) var fed: [UInt8] = []
    private(set) var screens: [[UInt8]] = []
    private(set) var themes: [RexTheme] = []
    let input: AsyncStream<[UInt8]>
    let sizes: AsyncStream<GridSize>
    private let inputSink: AsyncStream<[UInt8]>.Continuation
    private let sizeSink: AsyncStream<GridSize>.Continuation

    init() {
        (input, inputSink) = AsyncStream.makeStream(of: [UInt8].self)
        (sizes, sizeSink) = AsyncStream.makeStream(of: GridSize.self)
    }

    func feed(_ bytes: [UInt8]) { fed += bytes }
    func replaceScreen(with seed: [UInt8]) { screens.append(seed) }
    func applyTheme(_ theme: RexTheme) { themes.append(theme) }

    func type(_ text: String) { inputSink.yield(Array(text.utf8)) }
    func layout(_ size: GridSize) { sizeSink.yield(size) }
}

/// Everything a BlockSession test needs, wired together.
@MainActor
struct Harness {
    let recorder: Recorder
    let gate: Gate
    let controls: FakeControls
    let data: FakeData
    let renderer = FakeRenderer()
    let session: BlockSession
    /// What `terminal.size` reports as the owner.
    let sizeOwner: SizeOwner

    /// `before` runs first for every control request (to hold or fail one).
    init(
        holdFormat: Bool = false, ownerAfterDisown: String? = nil, rejectFirst: UInt8? = nil,
        retryDelay: Duration = .zero, retryDelays: [Duration]? = nil, stableAfter: Duration = .zero,
        giveBackDeadline: Duration = .seconds(3), seed: String = "SEED", seedPages: SeedPages? = nil,
        resumeDelays: [Duration] = [.milliseconds(10)], resumeWindow: Duration = .seconds(50),
        before: @escaping @Sendable (String) async throws -> Void = { _ in },
        clientID: @escaping @Sendable (Int) -> String = { _ in "client:me" }
    ) {
        let recorder = Recorder()
        let tickets = Recorder()
        let gate = Gate(closed: holdFormat)
        self.recorder = recorder
        self.gate = gate
        let sizeOwner = SizeOwner()
        self.sizeOwner = sizeOwner
        controls = FakeControls(clientID: clientID) {
            blockServer(
                recorder: recorder, tickets: tickets, formatGate: gate, ownerAfterDisown: ownerAfterDisown,
                sizeOwner: sizeOwner, seed: seed, seedPages: seedPages, before: before)
        }
        data = FakeData(recorder: recorder, rejectFirst: rejectFirst)
        session = BlockSession(
            sessionID: testSession, blockID: testBlock, controls: controls, data: data, renderer: renderer,
            retryDelays: retryDelays ?? [retryDelay], stableAfter: stableAfter, giveBackDeadline: giveBackDeadline,
            giveBacks: GiveBacks(), resumeDelays: resumeDelays, resumeWindow: resumeWindow)
    }

    /// open() → first layout → stream opened → snapshot + first resize → seeded → live.
    func goLive() async -> FakeStream? {
        session.open()
        renderer.layout(GridSize(columns: 50, rows: 20, cellWidthPx: 20, cellHeightPx: 40))
        guard await eventually({ await data.streams.count == 1 }), let stream = await data.last else { return nil }
        await stream.push(snapshotAndResize)
        guard await eventually({ session.state == .live }) else { return nil }
        return stream
    }

    /// The next stream after `count` streams, pushed to live.
    func goLiveAgain(streams count: Int) async -> FakeStream? {
        guard await eventually({ await data.streams.count == count }), let stream = await data.last else { return nil }
        await stream.push(snapshotAndResize)
        guard await eventually({ session.state == .live }) else { return nil }
        return stream
    }
}

/// Lets a test fail or hold chosen control requests (shared by every connection of a harness).
final class ServerScript: @unchecked Sendable {
    private let lock = NSLock()
    private var failures: [String: [any Error]] = [:]
    private var gates: [String: Gate] = [:]

    /// The next `method` request throws `error`.
    func failNext(_ method: String, with error: any Error) { lock.withLock { failures[method, default: []].append(error) } }

    /// `method` requests wait until the returned gate opens.
    func hold(_ method: String) -> Gate {
        let gate = Gate(closed: true)
        lock.withLock { gates[method] = gate }
        return gate
    }

    func before(_ method: String) async throws {
        let (error, gate): ((any Error)?, Gate?) = lock.withLock {
            let error = failures[method]?.isEmpty == false ? failures[method]!.removeFirst() : nil
            return (error, gates[method])
        }
        await gate?.wait()
        if let error { throw error }
    }
}

struct ScriptedFailure: Error, CustomStringConvertible {
    var description: String { "scripted failure" }
}

/// The themes a session reported (`onTheme`).
@MainActor
final class ThemeLog {
    var items: [RexTheme] = []
}
