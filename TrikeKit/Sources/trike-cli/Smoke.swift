import ArgumentParser
import Foundation
import TrikeClient
import TrikeProtocol
import TrikeSession

/// A renderer with no screen: keeps the output as text and reports one fixed grid size.
@MainActor
final class HeadlessRenderer: TerminalRenderer {
    private(set) var output = ""
    private(set) var seeds = 0
    let input: AsyncStream<[UInt8]>
    let sizes: AsyncStream<GridSize>
    private let sizeSink: AsyncStream<GridSize>.Continuation

    init(size: GridSize) {
        (input, _) = AsyncStream.makeStream(of: [UInt8].self)
        (sizes, sizeSink) = AsyncStream.makeStream(of: GridSize.self)
        sizeSink.yield(size)
    }

    func feed(_ bytes: [UInt8]) { output += String(decoding: bytes, as: UTF8.self) }

    func replaceScreen(with seed: [UInt8]) {
        seeds += 1
        output = String(decoding: seed, as: UTF8.self)
    }

    func applyTheme(_ theme: RexTheme) {}
}

/// Hands out `LiveDataConnector` streams and remembers the last one, so smoke can drop it; counts
/// the RESUMEs that went through.
final class DroppableConnector: DataConnecting, @unchecked Sendable {
    private let base: LiveDataConnector
    private let lock = NSLock()
    private var last: CountingStream?

    init(endpoint: ServerEndpoint) { base = LiveDataConnector(endpoint: endpoint) }

    func open(ticket: String) async throws -> any DataStream {
        let stream = CountingStream(try await base.open(ticket: ticket))
        lock.withLock { last = stream }
        return stream
    }

    func dropLast() async { await lock.withLock { last }?.drop() }

    /// RESUMEs that succeeded on the last stream.
    var resumes: Int { lock.withLock { last }?.resumes ?? 0 }
}

/// A data stream that counts its successful RESUMEs.
final class CountingStream: DataStream, @unchecked Sendable {
    private let base: any DataStream
    private let lock = NSLock()
    private var count = 0

    init(_ base: any DataStream) { self.base = base }

    var nonce: UInt64 { base.nonce }
    var resumes: Int { lock.withLock { count } }
    func receive() async throws -> [UInt8]? { try await base.receive() }
    func close() async { await base.close() }
    func closeCode() async -> Int? { await base.closeCode() }
    func drop() async { await base.drop() }
    func resume() async throws {
        try await base.resume()
        lock.withLock { count += 1 }
    }
}

/// Drives one BlockSession against a real server: live, typed input, drop + RESUME, suspend + size
/// restore, reconnect.
struct Smoke: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Exercise TrikeSession.BlockSession against a scratch block (a live check).")

    @OptionGroup var server: ServerOptions
    @Option var session: String
    @Option var block: String

    func run() async throws {
        try await Self.runSmoke(endpoint: try server.serverEndpoint(), session: session, block: block)
    }

    @MainActor
    static func runSmoke(endpoint: ServerEndpoint, session: String, block: String) async throws {
        let directory = Directory { token in
            try await ControlClient.connect(to: endpoint, name: "trike-cli smoke", reconnectToken: token)
        }
        let phone = GridSize(columns: 50, rows: 20)
        let renderer = HeadlessRenderer(size: phone)
        let connector = DroppableConnector(endpoint: endpoint)
        let blockSession = BlockSession(
            sessionID: session, blockID: block, controls: directory, data: connector, renderer: renderer)

        func waitFor(_ what: String, _ condition: @MainActor () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(15)
            while !condition() {
                if case .disconnected(let reason, false) = blockSession.state {
                    throw ValidationError("\(what): disconnected: \(reason)")
                }
                guard ContinuousClock.now < deadline else {
                    throw ValidationError("\(what): timed out in state \(blockSession.state)")
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            print("ok: \(what)")
        }
        func blockSize() async throws -> GridSize? {
            GridSize(
                sizeResult: try await directory.control().blockRequest(
                    sessionID: session, blockID: block, method: "com.superlogical.terminal.size"))
        }

        let before = try await blockSize()
        print("block size before: \(before.map(String.init(describing:)) ?? "unknown")")
        blockSession.open()
        try await waitFor("live with seed") { blockSession.state == .live && renderer.seeds == 1 }
        print("seed: \(renderer.output.utf8.count) bytes")
        let owned = try await blockSize()
        guard owned?.columns == phone.columns, owned?.rows == phone.rows else {
            throw ValidationError("block is \(owned.map(String.init(describing:)) ?? "?"), expected \(phone)")
        }
        print("ok: block resized to \(phone.columns)x\(phone.rows)")
        blockSession.sendText("echo trike-smoke-$((6*7))", submit: true)
        try await waitFor("typed command ran") { renderer.output.contains("trike-smoke-42") }

        await connector.dropLast()  // 1001: the stream waits on the server for a RESUME
        try await waitFor("resumed without a new seed") {
            connector.resumes == 1 && blockSession.state == .live && renderer.seeds == 1
        }
        blockSession.sendText("echo trike-resume-$((6*7))", submit: true)
        try await waitFor("typed command ran after the RESUME") { renderer.output.contains("trike-resume-42") }

        await blockSession.suspend()
        try await waitFor("suspended") { blockSession.state == .suspended }
        let after = try await blockSize()
        print("block size after suspend: \(after.map(String.init(describing:)) ?? "unknown")")
        guard after?.columns == before?.columns, after?.rows == before?.rows else {
            throw ValidationError("size not restored")
        }
        print("ok: size restored")

        blockSession.reconnect()
        try await waitFor("live again with a new seed") { blockSession.state == .live && renderer.seeds == 2 }
        await blockSession.close()
        await directory.disconnect()
        print("smoke passed")
    }
}
