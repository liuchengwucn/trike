import Foundation
import Testing
import TrikeProtocol
import TrikeSession

private let session = "session:s"
private let block = "block:b"

/// A server where the block is 120x40 and owned by the Mac until we take it.
private func sizeServer(recorder: Recorder, ownerAfterDisown: String? = nil) -> FakeControl {
    FakeControl(recorder: recorder) { method, _ in
        switch method {
        case "com.superlogical.terminal.size":
            return ["columns": 120, "rows": 40, "cell_width_px": 14, "cell_height_px": 28, "owner": "client:mac"]
        case "session.disown_block":
            var entry: [String: JSONValue] = ["block_id": .string(block)]
            if let ownerAfterDisown { entry["owner"] = .string(ownerAfterDisown) }
            return ["blocks": [.object(entry)]]
        default:
            return [:]
        }
    }
}

@MainActor
@Test func takeRecordsSizeOwnsAndResizes() async throws {
    let recorder = Recorder()
    let control = sizeServer(recorder: recorder)
    let policy = SizePolicy(sessionID: session, blockID: block)
    try await policy.take(GridSize(columns: 50, rows: 20, cellWidthPx: 20, cellHeightPx: 40), control: control)
    #expect(recorder.entries == ["com.superlogical.terminal.size", "session.own_block", "resize 50x20"])
    #expect(policy.original == GridSize(columns: 120, rows: 40, cellWidthPx: 14, cellHeightPx: 28))
    #expect(policy.owned)
}

@MainActor
@Test func sizeChangesAreDebounced() async throws {
    let recorder = Recorder()
    let control = sizeServer(recorder: recorder)
    let sleeper = ManualSleeper()
    let policy = SizePolicy(sessionID: session, blockID: block, sleep: sleeper.sleep)
    try await policy.take(GridSize(columns: 50, rows: 20), control: control)
    recorder.clear()

    policy.sizeChanged(GridSize(columns: 51, rows: 20), control: control)
    policy.sizeChanged(GridSize(columns: 52, rows: 20), control: control)
    policy.sizeChanged(GridSize(columns: 53, rows: 21), control: control)
    #expect(await eventually { sleeper.pending == 3 })
    sleeper.fireAll()
    await policy.settle()
    #expect(recorder.entries == ["resize 53x21"])

    // The size already sent: nothing to do.
    policy.sizeChanged(GridSize(columns: 53, rows: 21), control: control)
    await policy.settle()
    #expect(sleeper.pending == 0)
    #expect(recorder.entries == ["resize 53x21"])
}

@MainActor
@Test func releaseDisownsThenRestoresWhenNobodyOwns() async throws {
    let recorder = Recorder()
    let control = sizeServer(recorder: recorder)
    let policy = SizePolicy(sessionID: session, blockID: block)
    try await policy.take(GridSize(columns: 50, rows: 20), control: control)
    recorder.clear()
    #expect(try await policy.release(control: control))
    #expect(recorder.entries == ["session.disown_block", "resize 120x40"])
    #expect(!policy.owned)
    #expect(policy.original == nil)
}

@MainActor
@Test func releaseLeavesSizeToNextOwner() async throws {
    let recorder = Recorder()
    let control = sizeServer(recorder: recorder, ownerAfterDisown: "client:mac")
    let policy = SizePolicy(sessionID: session, blockID: block)
    try await policy.take(GridSize(columns: 50, rows: 20), control: control)
    recorder.clear()
    #expect(try await policy.release(control: control) == false)
    #expect(recorder.entries == ["session.disown_block"])
    #expect(policy.original == nil)  // the new owner sets the size
}

@MainActor
@Test func retakeKeepsTheOriginalSize() async throws {
    let recorder = Recorder()
    let control = sizeServer(recorder: recorder)
    let policy = SizePolicy(sessionID: session, blockID: block)
    try await policy.take(GridSize(columns: 50, rows: 20), control: control)
    // A reconnect takes again; terminal.size would now report our own size, so it is not asked.
    recorder.clear()
    try await policy.take(GridSize(columns: 50, rows: 20), control: control)
    #expect(recorder.entries == ["session.own_block", "resize 50x20"])
    #expect(policy.original?.columns == 120)
}

@MainActor
@Test func releaseWithoutConnectionOnlyForgets() async throws {
    let recorder = Recorder()
    let control = sizeServer(recorder: recorder)
    let policy = SizePolicy(sessionID: session, blockID: block)
    try await policy.take(GridSize(columns: 50, rows: 20), control: control)
    recorder.clear()
    #expect(try await policy.release(control: nil) == false)
    #expect(recorder.entries.isEmpty)
    #expect(!policy.owned)
    #expect(policy.original?.columns == 120)  // restored by whoever takes it next
}

@MainActor
@Test func aFailedGiveBackKeepsTheOriginalSize() async throws {
    let recorder = Recorder()
    let server = sizeServer(recorder: Recorder())
    let failDisown = FailFlag()
    let control = FakeControl(recorder: recorder) { method, payload in
        if method == "session.disown_block", failDisown.isSet { throw ScriptedFailure() }
        return try await server.request(method, payload)
    }
    let policy = SizePolicy(sessionID: session, blockID: block)
    try await policy.take(GridSize(columns: 50, rows: 20), control: control)
    failDisown.isSet = true
    await #expect(throws: ScriptedFailure.self) { try await policy.release(control: control) }
    #expect(policy.original?.columns == 120)

    // The next take restores to the Mac's size, not to ours.
    failDisown.isSet = false
    recorder.clear()
    try await policy.take(GridSize(columns: 50, rows: 20), control: control)
    #expect(recorder.entries == ["session.own_block", "resize 50x20"])
    #expect(try await policy.release(control: control))
    #expect(recorder.entries.last == "resize 120x40")
}

@MainActor
@Test func aStaleResizeFailureIsNotReported() async throws {
    let recorder = Recorder()
    let resizeGate = Gate(closed: true)
    let holdResize = FailFlag()
    let server = sizeServer(recorder: Recorder())
    let control = FakeControl(recorder: recorder) { method, payload in
        if method == "com.superlogical.terminal.resize", holdResize.isSet {
            await resizeGate.wait()
            throw ScriptedFailure()
        }
        return try await server.request(method, payload)
    }
    let sleeper = ManualSleeper()
    let policy = SizePolicy(sessionID: session, blockID: block, sleep: sleeper.sleep)
    var failures = 0
    var successes = 0
    policy.onResizeFailure = { _, _ in failures += 1 }
    policy.onResized = { successes += 1 }
    try await policy.take(GridSize(columns: 50, rows: 20), control: control)

    policy.sizeChanged(GridSize(columns: 50, rows: 12), control: control)
    #expect(await eventually { sleeper.pending == 1 })
    sleeper.fireAll()
    await policy.settle()
    #expect(successes == 1)

    holdResize.isSet = true
    policy.sizeChanged(GridSize(columns: 50, rows: 20), control: control)
    #expect(await eventually { sleeper.pending == 1 })
    sleeper.fireAll()
    #expect(await eventually { recorder.entries.last == "resize 50x20" })
    let release = Task { try await policy.release(control: control) }  // the resize is still in flight
    #expect(await eventually { recorder.entries.contains("session.disown_block") })
    await resizeGate.open()
    _ = try? await release.value
    try await Task.sleep(for: .milliseconds(20))
    #expect(failures == 0)
}

/// Like `ControlClient`: a request whose task is cancelled while it waits for the response
/// throws `CancellationError`, though the server has applied it.
private final class CancellationAwareControl: ControlTransport, @unchecked Sendable {
    let recorder: Recorder
    let resizeGate: Gate
    let holdResize = FailFlag()

    init(recorder: Recorder, resizeGate: Gate) {
        self.recorder = recorder
        self.resizeGate = resizeGate
    }

    func request(_ method: String, _ payload: JSONValue) async throws -> JSONValue {
        recorder.append(FakeControl.describe(method, payload))
        switch method {
        case "com.superlogical.terminal.size":
            return ["columns": 120, "rows": 40, "owner": "client:mac"]
        case "com.superlogical.terminal.resize" where holdResize.isSet:
            await resizeGate.wait()
            try Task.checkCancellation()
            return [:]
        default:
            return [:]
        }
    }

    var isClosed: Bool { false }
    func close() async {}
}

@MainActor
@Test func aNewerSizeDoesNotCancelAResizeInFlight() async throws {
    // On the phone: the keyboard goes down (50x12 → 50x20) while the 50x12 resize is in flight.
    let recorder = Recorder()
    let gate = Gate(closed: true)
    let control = CancellationAwareControl(recorder: recorder, resizeGate: gate)
    let sleeper = ManualSleeper()
    let policy = SizePolicy(sessionID: session, blockID: block, sleep: sleeper.sleep)
    var failures = 0
    var successes = 0
    policy.onResizeFailure = { _, _ in failures += 1 }
    policy.onResized = { successes += 1 }
    try await policy.take(GridSize(columns: 50, rows: 20), control: control)
    recorder.clear()

    control.holdResize.isSet = true
    policy.sizeChanged(GridSize(columns: 50, rows: 12), control: control)
    #expect(await eventually { sleeper.pending == 1 })
    sleeper.fireAll()
    #expect(await eventually { recorder.entries == ["resize 50x12"] })

    // Back to the size sent before: the block is about to be 50x12, so 50x20 has to go out again.
    policy.sizeChanged(GridSize(columns: 50, rows: 20), control: control)
    await gate.open()
    #expect(await eventually { sleeper.pending == 1 })
    sleeper.fireAll()
    await policy.settle()
    #expect(recorder.entries == ["resize 50x12", "resize 50x20"])
    #expect(failures == 0)
    #expect(successes == 2)
}

private final class FailFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}
