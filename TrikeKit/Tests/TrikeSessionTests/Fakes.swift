import Foundation
import TrikeClient
import TrikeProtocol
import TrikeSession

/// Every call the fakes see, in order, so tests can check ordering across objects.
final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []

    func append(_ entry: String) { lock.withLock { items.append(entry) } }
    var entries: [String] { lock.withLock { items } }
    func clear() { lock.withLock { items.removeAll() } }
}

/// A control connection that records each request (as `describe` renders it) and answers with
/// `responder`. Like a real connection, requests fail with `ConnectionClosed` once it is closed,
/// including those still waiting for their answer.
actor FakeControl: ControlTransport {
    typealias Responder = @Sendable (_ method: String, _ payload: JSONValue) async throws -> JSONValue

    private let recorder: Recorder
    private let responder: Responder
    private var closed = false
    private var inFlight: [Int: CheckedContinuation<JSONValue, Error>] = [:]
    private var nextID = 0

    init(recorder: Recorder, responder: @escaping Responder) {
        self.recorder = recorder
        self.responder = responder
    }

    func request(_ method: String, _ payload: JSONValue) async throws -> JSONValue {
        recorder.append(Self.describe(method, payload))
        if closed { throw Self.closedError }
        let id = nextID
        nextID += 1
        let responder = self.responder
        return try await withCheckedThrowingContinuation { continuation in
            inFlight[id] = continuation
            Task {
                do {
                    let result = try await responder(method, payload)
                    self.finish(id, .success(result))
                } catch {
                    self.finish(id, .failure(error))
                }
            }
        }
    }

    private func finish(_ id: Int, _ result: Result<JSONValue, Error>) {
        inFlight.removeValue(forKey: id)?.resume(with: result)
    }

    var isClosed: Bool { closed }

    func close() {
        closed = true
        recorder.append("control.close")
        let waiting = inFlight
        inFlight = [:]
        for continuation in waiting.values { continuation.resume(throwing: Self.closedError) }
    }

    static let closedError = ConnectionClosed(code: 1000, reason: nil, underlying: "fake control closed")

    func reopen() { closed = false }

    /// The method name, plus `WxH` for a resize, the text for a write and the args of a set_theme.
    static func describe(_ method: String, _ payload: JSONValue) -> String {
        let args = payload["args"]
        switch method {
        case "com.superlogical.terminal.set_theme":
            return "set_theme \(args?.compactJSON ?? "nil")"
        case "com.superlogical.terminal.resize":
            return "resize \(args?["columns"]?.intValue ?? -1)x\(args?["rows"]?.intValue ?? -1)"
        case "com.superlogical.terminal.write":
            return "write \(args?["data"]?.stringValue?.debugDescription ?? "nil")"
        default:
            return method
        }
    }
}

/// A sleep that returns only when the test fires it (for debounce tests).
@MainActor
final class ManualSleeper {
    private var waiters: [CheckedContinuation<Void, Never>] = []

    nonisolated var sleep: @Sendable (Duration) async throws -> Void {
        { _ in await self.wait() }
    }

    var pending: Int { waiters.count }

    func fireAll() {
        let waiters = self.waiters
        self.waiters = []
        for waiter in waiters { waiter.resume() }
    }

    private func wait() async {
        await withCheckedContinuation { waiters.append($0) }
    }
}

/// Polls `condition` every 5 ms until it holds or `timeout` passes.
@MainActor
func eventually(timeout: Duration = .seconds(2), _ condition: @MainActor () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return await condition()
}
