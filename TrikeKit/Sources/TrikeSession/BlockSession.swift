import Foundation
import Observation
import TrikeClient
import TrikeProtocol
import os

public enum BlockSessionState: Sendable, Equatable {
    /// Created, `open()` not called yet.
    case idle
    /// Control connection, `session.attach`, data ticket.
    case connecting
    /// Waiting for the renderer's grid; recording the Mac's size, `own_block`, `resize`.
    case sizing
    /// Data stream open; waiting for the first Rex message and the `format vt` seed.
    case seeding
    case live
    /// In the background grace period: the block was given back; the streams stay open and output
    /// still reaches the renderer until `unpark()` or `suspend()`.
    case parked
    /// Not connected. With `retrying`, a RESUME or the next attempt is under way (or scheduled:
    /// the backoff); otherwise it waits for `reconnect()` (the retry button, or coming back to the
    /// foreground).
    case disconnected(reason: String, retrying: Bool)
    /// Given back on `suspend()` (background) or `close()` (left the page).
    case suspended
    /// The block closed (data stream closed with 4000). Final.
    case blockClosed
}

/// The lifecycle of one open terminal block:
/// idle → connecting → sizing → seeding → live (⇄ parked). The data stream ending for a resumable
/// reason (close code 0, 1001, 1006, 1011, or a control connection loss, for which the stream is
/// dropped with 1001 rather than closed) first tries a RESUME on the same stream: the control
/// connection must still be this client (the current one, or a reconnect that continued it with
/// the reconnect token); then the stream continues where it stopped, without a new seed. A RESUME
/// that fails for the connection (still offline) is tried again with a backoff for up to 50 s after
/// the drop. If it fails otherwise, or for too long, it starts over from the start at once (new
/// ticket, take, seed). Input on a control connection that closed while the stream kept working
/// moves to the reconnect that continued the client, without a RESUME. Any other connection
/// failure: disconnected and retried from the start with a backoff (1, 2, 4, 8, 15 s, then every
/// 15 s) for as long as the session is open; the block or session gone: `.blockClosed`; any other
/// error: disconnected until `reconnect()`.
///
/// `park()` (background, grace period) gives the block back but keeps both connections; output
/// still reaches the renderer and ownership changes are ignored. `unpark()` takes the block again
/// and seeds again; a stream that ended while parked is resumed only then. `suspend()` gives the
/// block back (disown → resize back if nobody owns it → close the stream with 1000); `reconnect()`
/// starts over with a new ticket and a new seed.
///
/// The seed is fetched once the stream is open (at its first Rex message), not before: VT that
/// arrives while it is fetched is dropped. That output is mostly in the `terminal.format` result
/// already, but output made after the server ran `format` is lost too. A long scrollback is
/// fetched in pages (`fetchSeed`: `max_bytes`, then `blob_read`), and every page's round trip
/// lengthens the time in which output can be lost.
@MainActor
@Observable
public final class BlockSession {
    /// `terminal.format` arguments for the seed (same as `trike-cli mirror`).
    public static let formatArgs: JSONValue = [
        "format": "vt", "extra_cursor": true, "extra_modes": true, "extra_style": true,
        "extra_scrolling_region": true, "extra_charsets": true, "extra_keyboard": true,
        "extra_kitty_keyboard": true, "extra_tabstops": true,
    ]

    /// `max_bytes` for each page of the seed (`terminal.format`, then `blob_read`). Rex refuses a
    /// control response over 1 MiB and caps `max_bytes` at 960 KiB; it measures `max_bytes` after
    /// JSON escaping (VT's ESC becomes `\u001b`), so the cap would fit. Half that leaves room for
    /// the envelope and for any escaping the reply gets beyond what the server measured, for one
    /// more round trip per 512 KiB.
    public nonisolated static let seedPageBytes = 512 * 1024

    public let sessionID: String
    public let blockID: String
    public private(set) var state: BlockSessionState = .idle {
        didSet {
            if state != oldValue { TrikeLog.detail("block", "\(TrikeLog.short(blockID)) state \(state.logName)") }
        }
    }
    /// Set by a `child_exited` message. The value is unreliable: a shell that ran `exit 3` was
    /// reported as 0 (Rex 1.0.1).
    public private(set) var exitCode: Int?
    /// `own_block` or a `resize` failed: the block may not match the screen. Cleared by the next
    /// resize that goes through.
    public private(set) var sizeSyncFailed: Bool {
        get { flags.sizeSyncFailed }
        set { flags.sizeSyncFailed = newValue }
    }
    /// Another client (the Mac) took the block over: a `resize` message named another owner. The
    /// screen no longer fits the phone. Never retaken automatically: while it is set, grid changes
    /// are not sent, and the automatic retry after a failure reconnects without `own_block` or
    /// `resize` (it stays set). Only an explicit user action takes the block again and clears it:
    /// `retake()` (the banner's button), or `reconnect()` (the retry button, or coming back to the
    /// foreground). It also clears when the block comes back to us by itself, and on `suspend()` /
    /// `close()`.
    public private(set) var takenOver: Bool {
        get { flags.takenOver }
        set { flags.takenOver = newValue }
    }
    /// Set after the first successful seed and never reset: the UI tells a first load from a reload.
    public private(set) var hasSeeded = false
    /// A RESUME of the current stream is under way (with its retries): the state is
    /// `.disconnected(retrying: true)` meanwhile, but the screen stays as it is and the stream
    /// should continue without a reload, so the UI only changes its status dot.
    public private(set) var resuming = false

    /// The colors to give a block that has none when we own it (`applyThemeAtSeed`): the app's
    /// latest theme from any stream, i.e. the Mac's. nil: such a block keeps Rex's defaults.
    @ObservationIgnored public var preferredTheme: RexTheme?
    /// Called with every theme a `theme` message brings, except Rex's defaults.
    @ObservationIgnored public var onTheme: (@MainActor (RexTheme) -> Void)?

    /// Storage for `sizeSyncFailed` and `takenOver`, which share one observed property.
    private var flags = Flags()
    private struct Flags: Equatable {
        var sizeSyncFailed = false
        var takenOver = false
    }

    @ObservationIgnored private let controls: any ControlConnecting
    @ObservationIgnored private let data: any DataConnecting
    @ObservationIgnored private let renderer: any TerminalRenderer
    @ObservationIgnored private let sizePolicy: SizePolicy
    @ObservationIgnored private let sleep: SizePolicy.Sleep
    /// The waits before the 1st, 2nd, … retry; the last one repeats.
    @ObservationIgnored private let retryDelays: [Duration]
    /// The waits before the 2nd, 3rd, … RESUME try of one stream; the last one repeats.
    @ObservationIgnored private let resumeDelays: [Duration]
    /// How long after the drop a RESUME is still tried: the server keeps the stream (and a client
    /// whose control connection dropped) for 60 s.
    @ObservationIgnored private let resumeWindow: Duration
    /// The wait between RESUME tries, which `networkChanged()` and `invalidate()` cut short.
    @ObservationIgnored private var resumeWait: (id: Int, continuation: CheckedContinuation<Void, Never>)?
    @ObservationIgnored private var resumeWaits = 0
    @ObservationIgnored private let log = Logger(subsystem: "com.liuchengwu.trike", category: "BlockSession")

    /// Bumped whenever the current attempt is abandoned; every await in an attempt checks it.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var stream: (any DataStream)?
    /// The control connection the current attempt got from `controls`.
    @ObservationIgnored private var attemptControl: (any ControlTransport)?
    /// Set once the data stream is open: input and grid changes go out on it.
    @ObservationIgnored private var liveControl: (any ControlTransport)?
    /// Failed attempts since the session was last live for `stableAfter`: the index into
    /// `retryDelays`.
    @ObservationIgnored private var retryStep = 0
    /// How long the session must stay live before the backoff starts over: a link that drops
    /// right after every seed keeps backing off instead of cycling at the shortest step.
    @ObservationIgnored private let stableAfter: Duration
    /// `failed()` is closing what the attempt left (stream, maybe the control connection).
    @ObservationIgnored private var tearingDown = false
    /// `networkChanged()` came during the teardown: retry as soon as it is done.
    @ObservationIgnored private var retryWhenTornDown = false
    @ObservationIgnored private var finished = false
    @ObservationIgnored private var holding = false
    @ObservationIgnored private var heldBytes = 0
    /// Why the current attempt is being ended from outside its pump (seed or write failure). The
    /// stream is closed for it; the pump then throws this instead of reporting the close.
    @ObservationIgnored private var attemptFailure: Error?
    @ObservationIgnored private var latestSize: GridSize?
    /// Attempts waiting for the first grid; resumed with nil when the attempt is abandoned.
    @ObservationIgnored private var sizeWaiters: [CheckedContinuation<GridSize?, Never>] = []
    /// The give-back of a `park()`/`suspend()`/`close()` still in flight (also past the deadline
    /// those wait for). A new attempt, or `unpark()`, waits for it before taking the block, so the
    /// disown and the resize back come before its `terminal.size` and `own_block`.
    @ObservationIgnored private var shutdownTask: Task<Void, Never>?
    @ObservationIgnored private var shutdownCount = 0
    @ObservationIgnored private var filter = ReplyFilter()
    @ObservationIgnored private var flushGeneration = 0
    @ObservationIgnored private var outgoing: [UInt8] = []
    @ObservationIgnored private var sending = false
    @ObservationIgnored private var inputTask: Task<Void, Never>?
    @ObservationIgnored private var sizeTask: Task<Void, Never>?
    /// The client ID of the control connection the current attempt uses.
    @ObservationIgnored private var myClientID: String?
    /// The current stream's colors are applied: its `theme` message, or at the seed the defaults or
    /// `preferredTheme`.
    @ObservationIgnored private var streamThemeApplied = false
    /// A `theme` message came on the current stream: the block has colors; never `set_theme` it.
    @ObservationIgnored private var streamHasTheme = false
    /// `set_theme` was sent for the current stream.
    @ObservationIgnored private var themeSent = false
    /// A `terminal.format` seed is in flight for the current stream.
    @ObservationIgnored private var seedInFlight = false
    /// Another seed was asked for while one was in flight: run it when that one comes back.
    @ObservationIgnored private var seedAgain = false
    /// The take-over check in flight (`checkTakeOver`), by attempt generation and check number.
    @ObservationIgnored private var takeOverCheck: (generation: Int, id: Int)?
    @ObservationIgnored private var takeOverChecks = 0
    /// `park()`ed: the block is given back and the streams stay open (`.parked`; `.disconnected`
    /// without a retry if the attempt failed meanwhile). Cleared by `unpark()` and every new start.
    @ObservationIgnored private var isParked = false
    /// The pump of a stream that ended while parked, waiting for `unpark()` (true) or for the
    /// attempt to be abandoned (false).
    @ObservationIgnored private var unparkWaiters: [CheckedContinuation<Bool, Never>] = []
    /// The current stream has ended and the pump is recovering it (waiting for `unpark()`, then the
    /// RESUME). Recovery checks the control connection itself, so `abortAttempt` does nothing
    /// meanwhile, and `networkChanged()` leaves the RESUME in flight alone.
    @ObservationIgnored private var recovering = false
    /// `unpark()` came while recovering: the pump takes the block and seeds after the RESUME.
    @ObservationIgnored private var retakeAfterRecovery = false
    /// How long `park()`/`suspend()`/`close()` wait for the give-back before going on (it keeps
    /// running; a new take still waits for it).
    @ObservationIgnored private let giveBackDeadline: Duration
    /// Give-backs of this block by other instances (a page closed and opened again quickly).
    @ObservationIgnored private let giveBacks: GiveBacks
    /// Whether the terminal has bracketed paste on: the compose box's text goes as a paste only then.
    @ObservationIgnored private var paste = BracketedPasteTracker()

    /// `sleep` (for the retry delay and the resize debounce) defaults to `Task.sleep`.
    ///
    /// Never give a public parameter a closure default argument (`sleep: … = { try await … }`).
    /// Default arguments are emitted into every client module. With Swift 6.2.4, the async closure
    /// got a different async context size in this library (0x90) than in the app (0x80) under the
    /// same symbol. The linker keeps one copy, and a mismatched pair overran the closure's frame:
    /// the debug build crashed in `swift_task_alloc` ("freed pointer was not the last allocation"
    /// / SIGBUS). Take an optional and fill in the default inside the library instead.
    public convenience init(
        sessionID: String, blockID: String, controls: any ControlConnecting, data: any DataConnecting,
        renderer: any TerminalRenderer, sleep: SizePolicy.Sleep? = nil
    ) {
        self.init(
            sessionID: sessionID, blockID: blockID, controls: controls, data: data, renderer: renderer,
            retryDelays: Self.standardRetryDelays, stableAfter: .seconds(30), giveBackDeadline: .seconds(3),
            sleep: sleep)
    }

    /// 1, 2, 4, 8, 15 s, then every 15 s.
    static let standardRetryDelays: [Duration] = [.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(15)]
    /// 1, 2, 4, then every 8 s, for up to `standardResumeWindow` after the drop.
    static let standardResumeDelays: [Duration] = [.seconds(1), .seconds(2), .seconds(4), .seconds(8)]
    /// Short of the server's 60 s, so the last try still finds the stream.
    static let standardResumeWindow: Duration = .seconds(50)

    /// With the retry backoff given (tests); empty: no automatic retry. `giveBacks` defaults to the
    /// process-wide registry; tests pass their own, so sessions in parallel tests (all on the same
    /// test block ID) do not wait for each other. `resumeDelays` / `resumeWindow` default to the
    /// standard RESUME retries.
    init(
        sessionID: String, blockID: String, controls: any ControlConnecting, data: any DataConnecting,
        renderer: any TerminalRenderer, retryDelays: [Duration], stableAfter: Duration,
        giveBackDeadline: Duration = .seconds(3), giveBacks: GiveBacks? = nil, resumeDelays: [Duration]? = nil,
        resumeWindow: Duration? = nil, sleep: SizePolicy.Sleep? = nil
    ) {
        self.giveBacks = giveBacks ?? .shared
        let sleep = sleep ?? { try await Task.sleep(for: $0) }
        self.sessionID = sessionID
        self.blockID = blockID
        self.controls = controls
        self.data = data
        self.renderer = renderer
        self.retryDelays = retryDelays
        let resumeDelays = resumeDelays ?? Self.standardResumeDelays
        self.resumeDelays = resumeDelays.isEmpty ? [.zero] : resumeDelays
        self.resumeWindow = resumeWindow ?? Self.standardResumeWindow
        self.stableAfter = stableAfter
        self.giveBackDeadline = giveBackDeadline
        self.sleep = sleep
        sizePolicy = SizePolicy(sessionID: sessionID, blockID: blockID, sleep: sleep)
        sizePolicy.onResizeFailure = { [weak self] error, control in self?.resizeFailed(error, control: control) }
        sizePolicy.onResized = { [weak self] in self?.sizeSyncFailed = false }
    }

    // MARK: lifecycle

    /// Starts reading the renderer and connects. Only the first call does anything.
    public func open() {
        guard state == .idle, !finished, inputTask == nil else { return }
        let renderer = self.renderer
        inputTask = Task { [weak self] in
            for await bytes in renderer.input { self?.handleInput(bytes) }
        }
        sizeTask = Task { [weak self] in
            for await size in renderer.sizes { self?.handleSize(size) }
        }
        startAttempt()
    }

    /// Starts over (new ticket, new seed) after `suspend()` or a failure that stopped retrying. A
    /// user action: it takes the block even if it was taken over.
    public func reconnect() {
        guard !finished else { return }
        switch state {
        case .suspended, .disconnected(_, retrying: false):
            trace("reconnecting")
            retryStep = 0
            takenOver = false
            startAttempt()
        default:
            return
        }
    }

    /// Takes the block back from the client that took it over (`takenOver`): ends the current
    /// stream without a retry and starts over (own + resize + a fresh seed). The size recorded at
    /// the first take stays: nothing was given back, so the Mac's own size is still the one to
    /// restore later.
    public func retake() {
        guard !finished, takenOver else { return }
        trace("taking the block back from the other client")
        let stream = self.stream
        self.stream = nil
        liveControl = nil
        attemptControl = nil
        holding = false
        retryStep = 0
        takenOver = false
        startAttempt()  // bumps the generation first: the old pump ends quietly when its stream closes
        if let stream { Task { await stream.close() } }
    }

    /// The network came back or changed (`NWPathMonitor`): try again now rather than at the end of
    /// the backoff, which starts over from its shortest step. Does nothing unless disconnected. A
    /// block that was taken over stays with the other client (the attempt does not take it).
    public func networkChanged() {
        guard !finished, case .disconnected = state else { return }
        retryStep = 0
        // A RESUME in flight is the quickest way back: one waiting between its tries tries again
        // now; if it gives up, the full reopen starts at once.
        if recovering {
            endResumeWait(nil)
            return
        }
        // Parked (a failure in the background): nothing is retried until `unpark()`.
        guard !isParked else { return }
        if tearingDown {
            // An attempt now could pick up the control connection `failed()` is about to drop.
            retryWhenTornDown = true
            return
        }
        log.info("network changed: reconnecting now")
        trace("network changed: reconnecting now")
        startAttempt()  // bumps the generation: the backoff wait in `failed` gives up
    }

    /// The app is going to the background: give the block back and close the stream.
    public func suspend() async {
        switch state {
        case .idle, .suspended, .blockClosed: return
        default:
            trace("suspending: giving the block back, closing the stream")
            await shutDown()
        }
    }

    /// The page is going away: like `suspend()`, and stop for good.
    public func close() async {
        guard !finished else { return }
        finished = true
        inputTask?.cancel()
        sizeTask?.cancel()
        switch state {
        case .idle, .suspended, .blockClosed: invalidate()
        default:
            trace("closing: giving the block back, closing the stream")
            await shutDown()
        }
    }

    /// The app went to the background: give the block back (the Mac gets its size back at once) but
    /// keep both connections, so coming back within the grace period needs no reconnect. Only from
    /// `.live` / `.seeding`; in any other state this is `suspend()`. Returns once the give-back is
    /// done, or after `giveBackDeadline` (it then goes on in the background).
    public func park() async {
        guard !finished else { return }
        if isParked {
            // Parked already (back in the background before `unpark()` came): stay parked. Waits
            // for the give-back still in flight, if any.
            if let shutdownTask { await awaitGiveBack(shutdownTask) }
            return
        }
        switch state {
        case .live, .seeding: break
        default:
            await suspend()
            return
        }
        trace("parking: giving the block back, keeping the streams")
        isParked = true
        state = .parked
        takenOver = false
        takeOverCheck = nil  // its verdict would retake or mark a block that is meant to be the Mac's
        // `.seeding` starts while the stream is still opening: the block is already taken then.
        let control = liveControl ?? attemptControl
        await awaitGiveBack(startGiveBack { control })
    }

    /// Back in the foreground within the grace period: take the block again and seed again (output
    /// while parked was drawn at the other size). If the stream died meanwhile, the pump resumes
    /// it first, then takes and seeds.
    public func unpark() {
        guard isParked, !finished else { return }
        trace("unparking: taking the block again")
        isParked = false
        state = .seeding
        if recovering {
            retakeAfterRecovery = true
            let waiters = unparkWaiters
            unparkWaiters = []
            for waiter in waiters { waiter.resume(returning: true) }
            return
        }
        guard let control = liveControl else {
            startAttempt()
            return
        }
        let generation = self.generation
        Task { await self.retakeAfterPark(control: control, generation: generation) }
    }

    // MARK: input from the app

    /// Text from the compose box, plus Enter when `submit`: a bracketed paste when the terminal has
    /// bracketed paste on, otherwise the text as typed. Returns false, and sends nothing, while
    /// there is no stream to send on (the box then keeps the text).
    @discardableResult
    public func sendText(_ text: String, submit: Bool) -> Bool {
        guard liveControl != nil else { return false }
        // A key the reply filter still holds (a lone ESC typed just before) goes first. The start
        // of a possible reply stays held: flushing it would send half a reply as typed text.
        let held = filter.flushTyped()
        if !held.isEmpty { flushGeneration += 1 }  // nothing left for the pending flush timer
        return send(held + Array(InputEncoder.encode(text, submit: submit, bracketed: paste.enabled).utf8))
    }

    // MARK: one attempt

    /// Abandons the current attempt: bumps `generation`, drops queued input (it belonged to that
    /// connection) and wakes an attempt waiting for a grid, or a pump waiting for `unpark()`.
    private func invalidate() {
        generation += 1
        retryWhenTornDown = false
        recovering = false
        resuming = false
        endResumeWait(nil)  // the RESUME waiting in it sees the new generation and gives up
        retakeAfterRecovery = false
        outgoing = []
        let waiters = sizeWaiters
        sizeWaiters = []
        for waiter in waiters { waiter.resume(returning: nil) }
        let parkedPumps = unparkWaiters
        unparkWaiters = []
        for waiter in parkedPumps { waiter.resume(returning: false) }
    }

    /// Sets `.connecting` before returning, so a `suspend()` or `close()` in the same turn sees
    /// the attempt.
    private func startAttempt() {
        invalidate()
        let generation = self.generation
        state = .connecting
        isParked = false
        exitCode = nil
        attemptFailure = nil
        attemptControl = nil
        paste.reset()  // the new seed sets it again
        Task { await self.runAttempt(generation) }
    }

    private func runAttempt(_ generation: Int) async {
        do {
            try await connectAndPump(generation)
        } catch {
            await failed(generation, error: error)
        }
    }

    private func checkCurrent(_ generation: Int) throws {
        if generation != self.generation { throw CancellationError() }
    }

    private func connectAndPump(_ generation: Int) async throws {
        try checkCurrent(generation)
        let connection = try await controls.connection()
        try checkCurrent(generation)
        let control = connection.transport
        attemptControl = control
        myClientID = connection.clientID
        _ = try await controlSide { try await control.request("session.attach", ["session_id": .string(self.sessionID)]) }
        try checkCurrent(generation)
        let ticket = try await newTicket(control)
        try checkCurrent(generation)

        state = .sizing
        guard let size = await firstSize() else { throw CancellationError() }
        try checkCurrent(generation)
        while let shutdownTask {
            await shutdownTask.value
            try checkCurrent(generation)
        }
        if takenOver {
            // The automatic retry after a failure: the block stays with the client that took it
            // over until the user takes it back.
            log.info("reconnecting without taking the block: it was taken over")
            trace("connected without taking the block: it is in use elsewhere")
        } else {
            guard await otherGiveBacksDone(generation) else { throw CancellationError() }
            do {
                try await sizePolicy.take(size, control: control)
                sizeSyncFailed = false
                trace("took the block (\(size.columns)x\(size.rows))")
            } catch {
                try checkCurrent(generation)
                if Self.isConnectionError(error) { throw ControlConnectionLost(underlying: error) }
                sizeSyncFailed = true
                log.error("own/resize failed: \(String(describing: error), privacy: .public)")
                trace("taking the block failed: \(TrikeLog.describe(error))")
            }
            try checkCurrent(generation)
        }

        state = .seeding
        let stream: any DataStream
        do {
            stream = try await data.open(ticket: ticket)
        } catch let rejected as DataRejected where rejected.code == 0x01 {
            // Stale ticket (it was issued before sizing): get a new one and try once more.
            try checkCurrent(generation)
            let fresh = try await newTicket(control)
            try checkCurrent(generation)
            stream = try await data.open(ticket: fresh)
        }
        guard generation == self.generation else {
            await stream.close()
            throw CancellationError()
        }
        self.stream = stream
        liveControl = control
        // A grid change while sizing and opening only updated `latestSize`; send it now.
        if let latestSize, latestSize != size, !takenOver { sizePolicy.sizeChanged(latestSize, control: control) }
        try await pump(stream, control: control, generation: generation)
    }

    private func newTicket(_ control: any ControlTransport) async throws -> String {
        let result = try await controlSide {
            try await control.request(
                "data.connect",
                [
                    "session_id": .string(self.sessionID), "block_id": .string(self.blockID),
                    "data_ref_id": "terminal", "subprotocol": .string(DataHandshake.subprotocolTerminal),
                ])
        }
        guard let ticket = result["ticket"]?.stringValue else { throw ProtocolViolation("data.connect returned no ticket") }
        return ticket
    }

    /// The renderer's grid; nil when the attempt was abandoned while waiting.
    private func firstSize() async -> GridSize? {
        if let latestSize { return latestSize }
        return await withCheckedContinuation { sizeWaiters.append($0) }
    }

    /// Reads the stream until it closes. VT between the first Rex message and the `format` result
    /// is dropped (the seed already holds most of it).
    ///
    /// When the stream ends for a resumable reason it is resumed (`tryResume`) and read on with the
    /// same parser: the byte stream continues exactly where it stopped, so a message cut in two
    /// by the drop is completed, and `seenMessage` stays set (no new seed for the stream). A
    /// stream that ended while parked waits for `unpark()` first.
    private func pump(_ stream: any DataStream, control: any ControlTransport, generation: Int) async throws {
        var parser = TerminalStreamParser(nonce: stream.nonce)
        var seenMessage = false
        holding = false
        heldBytes = 0
        seedInFlight = false
        seedAgain = false
        streamThemeApplied = false
        streamHasTheme = false
        themeSent = false
        var control = control
        while true {
            while let chunk = try await stream.receive() {
                guard generation == self.generation else { return }
                for event in try parser.feed(chunk) {
                    switch event {
                    case .snapshot:
                        continue
                    case .vt(_, let bytes):
                        if holding {
                            heldBytes += bytes.count
                        } else {
                            renderer.feed(bytes)
                            paste.feed(bytes)
                        }
                    case .message(_, let payload):
                        // `liveControl`: input may have moved the stream to a reconnect that
                        // continued our client (`replaceClosedControl`).
                        let current = liveControl ?? control
                        if !seenMessage {
                            seenMessage = true
                            startSeed(control: current, generation: generation)
                        }
                        handleMessage(payload, control: current, generation: generation)
                    }
                }
            }
            guard generation == self.generation else { return }
            let droppedAt = ContinuousClock.now
            recovering = true
            let failure = attemptFailure
            let code = await stream.closeCode()
            guard generation == self.generation else { return }
            if failure == nil && code == 4000 {
                log.info("block closed")
                trace("block closed")
                self.stream = nil
                liveControl = nil
                attemptControl = nil
                invalidate()
                takenOver = false
                state = .blockClosed
                return
            }
            let ended: any Error = failure ?? DataStreamEnded(code: code ?? 0)
            guard Self.resumable(ended) else { throw ended }
            if isParked {
                log.info("stream ended while parked: waiting for the foreground")
                guard await waitForUnpark(), generation == self.generation else { return }
            }
            guard let resumed = await tryResume(stream, generation: generation, reason: ended, droppedAt: droppedAt)
            else {
                throw RecoveryFailed(underlying: ended)
            }
            recovering = false
            control = resumed
            if retakeAfterRecovery {
                retakeAfterRecovery = false
                await retakeAfterPark(control: control, generation: generation)
            } else {
                // A seed lost with the old control connection: ask again on the new one.
                if holding && !seedInFlight {
                    seedAgain = false  // this seed is the one asked for
                    startSeed(control: control, generation: generation)
                }
                state = !seenMessage || holding ? .seeding : .live
            }
        }
    }

    /// A stream that ended this way can be continued with a RESUME: a network failure (0, 1006),
    /// going away (1001: our drop, or the server's keepalive), a server error (1011), or a control
    /// connection loss (the stream was dropped for it). 1000 (closed on purpose), 4000 (block
    /// closed) and anything else start over.
    nonisolated static func resumable(_ error: any Error) -> Bool {
        if error is ControlConnectionLost { return true }
        guard let ended = error as? DataStreamEnded else { return false }
        return [0, 1001, 1006, 1011].contains(ended.code)
    }

    /// RESUME on the same stream: the control connection must still be this client (the current
    /// one, or a reconnect that continued it with its token). Returns the control connection to
    /// use, or nil to fall back to a full reopen (the caller throws `RecoveryFailed`).
    ///
    /// After a data-only drop (0, 1006) `controls.connection()` may hand back a control connection
    /// that died silently with it. It is used anyway: disconnecting it would send a close frame,
    /// which ends the client that the token, its other blocks and this stream's RESUME depend on.
    /// A dead one fails its next request within the keepalive window, and the stream is then
    /// dropped and resumed again on a reconnect.
    ///
    /// On a reconnected (continued) client, the server may have handed the block to the Mac while
    /// our connection was gone (a block's size follows its owner), so the owner is asked on the
    /// new connection: still us, the grid is sent again even if unchanged;
    /// anyone else (and not taken over before), the pump takes the block and seeds again, as the
    /// full reopen would.
    ///
    /// A try that fails for the connection (offline: the control connection does not come back, or
    /// the data connection fails) is tried again after `resumeDelays` (1, 2, 4, 8, 8 … s;
    /// `networkChanged()` cuts a wait short), until `resumeWindow` after the drop: the server keeps
    /// the stream, and a client whose control connection dropped, for 60 s. A refused RESUME, a new
    /// client, or a failure after the stream was resumed (the owner check) falls back at once.
    private func tryResume(
        _ stream: any DataStream, generation: Int, reason: any Error, droppedAt: ContinuousClock.Instant
    ) async -> (any ControlTransport)? {
        guard let me = myClientID else { return nil }
        let previous = liveControl ?? attemptControl
        // Nothing goes out on the old connection meanwhile: input is refused (the compose box keeps
        // its text), and grid changes only update `latestSize`, sent once resumed.
        liveControl = nil
        state = .disconnected(reason: String(describing: reason), retrying: true)
        resuming = true
        defer { if generation == self.generation { resuming = false } }
        log.info("trying RESUME after: \(String(describing: reason), privacy: .public)")
        trace("stream dropped (\(TrikeLog.describe(reason))): trying RESUME")
        guard let connection = await resumeStream(stream, me: me, generation: generation, droppedAt: droppedAt) else {
            return nil
        }
        let control = connection.transport
        attemptControl = control
        if let previous, control === previous {
            let checking = takeOverCheck?.generation == generation
            if let latestSize, !takenOver, !checking { sizePolicy.sizeChanged(latestSize, control: control) }
        } else {
            // A check on the old connection would fail or answer for the old connection.
            takeOverCheck = nil
            do {
                guard let retake = try await ownerOnContinuedClient(control, me: me, generation: generation) else {
                    return nil
                }
                if retake { retakeAfterRecovery = true }
            } catch {
                // Lost again, after the stream was resumed: like any other recovery failure, full reopen.
                log.error("owner check after the RESUME failed: \(String(describing: error), privacy: .public)")
                trace("owner check after the RESUME failed: \(TrikeLog.describe(error))")
                return nil
            }
        }
        liveControl = control
        attemptFailure = nil
        log.info("resumed")
        trace("RESUME succeeded\(control === previous ? "" : " on a continued client")")
        return control
    }

    /// The RESUME itself, with its retries (see `tryResume`): the control connection to use once the
    /// stream is resumed, or nil to fall back to a full reopen.
    private func resumeStream(
        _ stream: any DataStream, me: String, generation: Int, droppedAt: ContinuousClock.Instant
    ) async -> ControlConnection? {
        var tries = 0
        while true {
            do {
                let connection = try await controls.connection()
                guard generation == self.generation else { return nil }
                guard connection.clientID == me else {
                    log.info("control connection is a new client: full reopen")
                    trace("RESUME not possible: the control connection is a new client")
                    attemptControl = nil  // healthy, and not ours to drop
                    return nil
                }
                try await stream.resume()
                guard generation == self.generation else { return nil }
                return connection
            } catch {
                guard generation == self.generation else { return nil }
                let reason = String(describing: error)
                guard Self.resumeRetryable(error) else {
                    log.error("RESUME failed: \(reason, privacy: .public)")
                    trace("RESUME failed: \(TrikeLog.describe(error))")
                    return nil
                }
                let delay = resumeDelays[min(tries, resumeDelays.count - 1)]
                tries += 1
                guard ContinuousClock.now + delay - droppedAt <= resumeWindow else {
                    log.error("RESUME failed, giving up (too long since the drop): \(reason, privacy: .public)")
                    trace("RESUME failed, giving up (too long since the drop): \(TrikeLog.describe(error))")
                    return nil
                }
                log.info("RESUME failed, trying again in \(delay, privacy: .public): \(reason, privacy: .public)")
                trace("RESUME failed, trying again in \(delay): \(TrikeLog.describe(error))")
                await waitBeforeResume(delay)
                guard generation == self.generation else { return nil }
            }
        }
    }

    /// A RESUME try that failed this way is worth another: the connection failed (or the control
    /// connection could not be had). Not a refusal (`DataRejected`: the stream or its count is
    /// gone, or the server is busy), nor a protocol error.
    nonisolated static func resumeRetryable(_ error: any Error) -> Bool {
        if error is DataRejected { return false }
        return classify(error) == .connection
    }

    /// Waits `delay` between RESUME tries; `endResumeWait` ends it early.
    private func waitBeforeResume(_ delay: Duration) async {
        resumeWaits += 1
        let id = resumeWaits
        let sleep = self.sleep
        await withCheckedContinuation { continuation in
            resumeWait = (id, continuation)
            Task { [weak self] in
                try? await sleep(delay)
                self?.endResumeWait(id)
            }
        }
    }

    /// Ends the RESUME wait `id` (nil: whichever is running).
    private func endResumeWait(_ id: Int?) {
        guard let wait = resumeWait, id == nil || wait.id == id else { return }
        resumeWait = nil
        wait.continuation.resume()
    }

    /// On a control connection that continued our client after its connection dropped (a RESUME on
    /// it, or input moved to it), the server may have handed the block to the Mac meanwhile, so the
    /// owner is asked. Us: the grid is sent again even if unchanged (seeding again first if it had
    /// been taken over). Anyone else (or unknown), and not taken over before: returns true, the
    /// caller takes the block again and seeds. nil: the attempt was abandoned meanwhile. Throws
    /// `ControlConnectionLost` if this connection is lost too.
    private func ownerOnContinuedClient(_ control: any ControlTransport, me: String, generation: Int) async throws
        -> Bool?
    {
        let owner: String?
        do {
            let size = try await controlSide {
                try await control.blockRequest(
                    sessionID: self.sessionID, blockID: self.blockID, method: "com.superlogical.terminal.size")
            }
            guard generation == self.generation else { return nil }
            owner = size["owner"]?.stringValue
        } catch let lost as ControlConnectionLost {
            throw lost
        } catch {
            guard generation == self.generation else { return nil }
            log.error("owner check after the reconnect failed: \(String(describing: error), privacy: .public)")
            owner = nil  // unknown: take it again
        }
        if owner == me {
            // Handed back: seed again (while recovering, only marked; the pump seeds once resumed).
            if takenOver { ownedAgain(control: control, generation: generation) }
            if let latestSize { sizePolicy.resendSize(latestSize, control: control) }
            return false
        }
        guard !takenOver else { return false }
        log.info("block is \(owner ?? "nobody", privacy: .public)'s after the reconnect: taking it again")
        trace("block was handed on while the connection was gone: taking it again")
        return true
    }

    private func waitForUnpark() async -> Bool {
        await withCheckedContinuation { unparkWaiters.append($0) }
    }

    /// Back from the background: wait for a give-back still in flight, take the block again and
    /// seed again.
    private func retakeAfterPark(control: any ControlTransport, generation: Int) async {
        while let shutdownTask {
            await shutdownTask.value
            guard generation == self.generation else { return }
        }
        guard await otherGiveBacksDone(generation) else { return }
        guard !isParked else { return }  // parked again meanwhile
        state = .seeding
        if let size = latestSize {
            do {
                try await sizePolicy.take(size, control: control)
                sizeSyncFailed = false
            } catch {
                guard generation == self.generation else { return }
                if Self.isConnectionError(error) {
                    // Retaken after the RESUME, whether this drops the stream or the stream ended
                    // on its own meanwhile (then this failure is ignored).
                    retakeAfterRecovery = true
                    await abortAttempt(generation, control: control, ControlConnectionLost(underlying: error))
                    return
                }
                sizeSyncFailed = true
                log.error("own/resize after the grace period failed: \(String(describing: error), privacy: .public)")
            }
            guard generation == self.generation, !isParked else { return }
        }
        startSeed(control: control, generation: generation)
    }

    /// Holds live VT and replaces the screen with a `terminal.format` seed. With a seed
    /// already in flight (the block was taken over and handed back before the first seed came back),
    /// asks for one more after it instead of running two at once: the answer in flight may show the
    /// screen from before the hand-back.
    private func startSeed(control: any ControlTransport, generation: Int) {
        holding = true
        guard !seedInFlight else {
            seedAgain = true
            return
        }
        seedInFlight = true
        heldBytes = 0
        Task { await self.seed(control: control, generation: generation) }
    }

    private func seed(control: any ControlTransport, generation: Int) async {
        do {
            // Between pages: stop reading once this seed is stale (a new attempt) or superseded
            // (`seedAgain`); both are handled below as for a one-page seed.
            let fetched = try await controlSide {
                try await Self.fetchSeed(
                    control: control, sessionID: self.sessionID, blockID: self.blockID, pageBytes: Self.seedPageBytes,
                    proceed: { generation == self.generation && !self.seedAgain })
            }
            guard generation == self.generation else { return }
            seedInFlight = false
            if seedAgain {
                seedAgain = false
                startSeed(control: liveControl ?? control, generation: generation)
                return
            }
            guard let content = fetched else { return }  // not reached: abandoned only for the two above
            applyThemeAtSeed()
            renderer.replaceScreen(with: Array(content.utf8))
            paste.reset()
            paste.feed(Array(content.utf8))
            log.info("seeded \(content.utf8.count) bytes; dropped \(self.heldBytes) bytes of VT meanwhile")
            holding = false
            heldBytes = 0
            if !hasSeeded { trace("live: first screen \(content.utf8.count) bytes") }
            hasSeeded = true
            // Parked: stays `.parked` (`unpark()` seeds again). Recovering: the pump sets the state
            // once the stream is resumed.
            guard !isParked, !recovering else { return }
            state = .live
            resetBackoffWhenStable(generation)
        } catch {
            guard generation == self.generation else { return }
            seedInFlight = false
            if let live = liveControl, live !== control {
                // Sent on the connection before a RESUME (the pump did not ask again while it was
                // in flight): ask again on the current one.
                seedAgain = false  // this seed is the one asked for
                startSeed(control: live, generation: generation)
                return
            }
            // Recovering (`liveControl` nil): ignored below; `holding` stays set and the pump seeds
            // once the stream is resumed.
            await abortAttempt(generation, control: control, error)
        }
    }

    /// Fetches the seed: `terminal.format` (`formatArgs`) with `max_bytes`, then, while the reply
    /// names a result with more to read, `blob_read` pages from it, each at an offset of the UTF-8
    /// bytes received so far. A control response is capped at 1 MiB, so one `format` of a long
    /// scrollback fails with `too_large`. Rex keeps the result about five minutes:
    /// a `not_found` from `blob_read` starts over once, and a second one throws `SeedExpired`.
    /// `proceed` is asked after every reply; false abandons the fetch and returns nil. Errors are
    /// the transport's, unwrapped.
    public static func fetchSeed(
        control: any ControlTransport, sessionID: String, blockID: String, pageBytes: Int,
        proceed: () -> Bool
    ) async throws -> String? {
        guard case .object(var args) = formatArgs else { preconditionFailure("formatArgs is an object") }
        args["max_bytes"] = .int(pageBytes)
        var startedOver = false
        while true {
            let first = try await control.blockRequest(
                sessionID: sessionID, blockID: blockID, method: "com.superlogical.terminal.format",
                args: .object(args))
            guard proceed() else { return nil }
            guard var content = first["content"]?.stringValue else {
                throw ProtocolViolation("terminal.format returned no content")
            }
            // `id` only when more remains (older servers send no `eof`).
            var resultID = first["eof"]?.boolValue == true ? nil : first["id"]?.intValue
            var received = content.utf8.count
            var expired = false
            while let id = resultID {
                let page: JSONValue
                do {
                    page = try await control.blockRequest(
                        sessionID: sessionID, blockID: blockID, method: "com.superlogical.terminal.blob_read",
                        args: ["id": .int(id), "offset": .int(received), "max_bytes": .int(pageBytes)])
                } catch let error as RexError where error.code == "not_found" {
                    if startedOver { throw SeedExpired(underlying: error) }
                    expired = true
                    break
                }
                guard proceed() else { return nil }
                guard let data = page["data"]?.stringValue, let eof = page["eof"]?.boolValue else {
                    throw ProtocolViolation("terminal.blob_read returned no data or eof")
                }
                guard eof || !data.isEmpty else {
                    throw ProtocolViolation("terminal.blob_read returned nothing at offset \(received)")
                }
                content += data
                received += data.utf8.count
                resultID = eof ? nil : page["id"]?.intValue ?? id
            }
            if !expired { return content }
            startedOver = true
        }
    }

    /// The colors at a seed. A stream sends no `theme` when the block has none (its colors are
    /// Rex's defaults): a block the Mac never showed, since each client sets its own colors and they
    /// follow the owner, like the size. Owning such a block with a `preferredTheme` known: give it
    /// that (`set_theme`, best-effort) and draw it at once; the server echoes a `theme` message.
    /// Otherwise the defaults, dropping an earlier stream's colors. Never over a `theme` message.
    private func applyThemeAtSeed() {
        if !streamHasTheme, !themeSent, !takenOver, !isParked, !recovering, let control = liveControl,
            let theme = preferredTheme, theme != RexTheme()
        {
            themeSent = true
            streamThemeApplied = true
            renderer.applyTheme(theme)
            let generation = self.generation
            Task { await self.setTheme(theme, control: control, generation: generation) }
        } else if !streamThemeApplied {
            streamThemeApplied = true
            renderer.applyTheme(RexTheme())
        }
    }

    /// `com.superlogical.terminal.set_theme`: our colors for the block (they apply while we own it).
    /// A failure is only logged; a lost connection shows up on the stream or the next request.
    private func setTheme(_ theme: RexTheme, control: any ControlTransport, generation: Int) async {
        do {
            _ = try await control.blockRequest(
                sessionID: sessionID, blockID: blockID, method: "com.superlogical.terminal.set_theme",
                args: theme.setThemeArgs)
            log.info("block had no theme: set the preferred one")
        } catch {
            guard generation == self.generation else { return }
            log.error("set_theme failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// Starts the backoff over once this attempt has stayed live for `stableAfter`.
    private func resetBackoffWhenStable(_ generation: Int) {
        let sleep = self.sleep
        let stableAfter = self.stableAfter
        Task { [weak self] in
            try? await sleep(stableAfter)
            guard let self, generation == self.generation, self.state == .live else { return }
            self.retryStep = 0
        }
    }

    private func handleMessage(_ payload: JSONValue, control: any ControlTransport, generation: Int) {
        switch payload["type"]?.stringValue {
        case "theme":
            let theme = RexTheme(message: payload)
            streamHasTheme = true
            streamThemeApplied = true
            renderer.applyTheme(theme)
            if theme != RexTheme() { onTheme?(theme) }
        case "child_exited":
            exitCode = payload["exit_code"]?.intValue ?? 0
        case "resize":
            log.debug("resize message \(payload.compactJSON, privacy: .public)")
            ownerChanged(payload["owner"]?.stringValue, control: control, generation: generation)
        default:
            break  // unknown types are skipped
        }
    }

    /// A `resize` message names the block's owner. Another client: taken over (until `retake()`),
    /// once `checkTakeOver` has confirmed it. Us again while taken over (the Mac gave it back and
    /// we were next in line): the screen was drawn at the other size, so seed it again. No owner
    /// leaves `takenOver` as it is: the block is still at the other client's size, and retaking it
    /// is the user's call.
    /// Parked: ignored; the block is meant to be someone else's until `unpark()` takes it again.
    private func ownerChanged(_ owner: String?, control: any ControlTransport, generation: Int) {
        guard !isParked else { return }
        guard let owner, let me = myClientID else { return }
        let checking = takeOverCheck?.generation == generation
        if owner != me {
            guard !takenOver, !checking else { return }
            takeOverChecks += 1
            let id = takeOverChecks
            takeOverCheck = (generation, id)
            Task { await self.checkTakeOver(by: owner, me: me, control: control, generation: generation, id: id) }
        } else if takenOver || checking {
            // Handed back, or the check is moot: ours again either way.
            takeOverCheck = nil
            ownedAgain(control: control, generation: generation)
        }
    }

    /// The block is ours again after a take-over (or what looked like one): the screen was drawn at
    /// the other client's size, so seed it again, and send the grid, whose changes were held back
    /// meanwhile (a no-op if it is the size sent last). While the stream is being recovered, only
    /// marks the seed as wanted: the pump seeds and sends the grid once it is resumed.
    private func ownedAgain(control: any ControlTransport, generation: Int) {
        log.info("block is ours again; seeding again")
        trace("the block is ours again: seeding again")
        takenOver = false
        if recovering {
            holding = true
            return
        }
        state = .seeding
        startSeed(control: control, generation: generation)
        if let latestSize { sizePolicy.sizeChanged(latestSize, control: control) }
    }

    /// A `resize` named another owner. That is also what the server sends when it has dropped *our*
    /// control connection (it hands the block back to the Mac) while this data stream still works,
    /// e.g. on a flapping network. So it is checked with a `terminal.size` on our control
    /// connection, beside the pump:
    /// - the connection is closed, or the request fails with `ConnectionClosed`: our connection is
    ///   lost; end the attempt, and the retry takes the block again;
    /// - another owner, or nobody (the block is not ours): taken over;
    /// - us: it was taken and handed back before the stream said so; seed again.
    /// No local timeout: a slow answer on a live connection must still end in the banner (a
    /// retry would take the block from the Mac), and a dead connection fails its pending requests
    /// within the keepalive window. Any other error (the server answered) counts as taken over.
    /// A newer attempt, or a hand-back on the stream meanwhile, makes the verdict stale.
    private func checkTakeOver(
        by owner: String, me: String, control: any ControlTransport, generation: Int, id: Int
    ) async {
        defer { if takeOverCheck?.id == id { takeOverCheck = nil } }
        var lost: (any Error)?
        var current: String?
        if await control.isClosed {
            lost = ConnectionClosed(code: 0, reason: nil, underlying: "control connection closed")
        } else {
            do {
                let size = try await control.blockRequest(
                    sessionID: sessionID, blockID: blockID, method: "com.superlogical.terminal.size")
                current = size["owner"]?.stringValue
            } catch {
                let closed = await control.isClosed
                if closed || error is ConnectionClosed || error is ControlConnectionLost {
                    lost = error
                } else {
                    log.error("take-over check failed: \(String(describing: error), privacy: .public)")
                    current = owner
                }
            }
        }
        guard generation == self.generation, takeOverCheck?.id == id else { return }
        takeOverCheck = nil
        if let lost {
            log.error(
                "resize named \(owner, privacy: .public) and the control connection is gone: \(String(describing: lost), privacy: .public)"
            )
            await abortAttempt(generation, control: control, ControlConnectionLost(underlying: lost))
        } else if current == me {
            ownedAgain(control: control, generation: generation)
        } else {
            log.info("block taken over by \(current ?? "nobody", privacy: .public)")
            trace(current == nil ? "the block was given up by this client" : "taken over by another client")
            takenOver = true
        }
    }

    /// Ends the current attempt from outside its pump, for a failure of a request sent on `control`.
    /// A control connection loss drops the stream (1001), so the pump can resume it on a reconnected
    /// control connection; anything else closes it, and the pump throws `error`, which runs `failed`
    /// (and the retry).
    ///
    /// Ignored unless `control` is still the connection the stream is used with: a late failure
    /// from the connection before a RESUME must not end the resumed stream (a resume keeps the
    /// generation). That also covers recovery (`liveControl` is nil then), which checks the control
    /// connection itself.
    private func abortAttempt(_ generation: Int, control: any ControlTransport, _ error: any Error) async {
        guard generation == self.generation, attemptFailure == nil, !recovering else { return }
        guard let live = liveControl, live === control else {
            log.info("ignoring a failure from an earlier control connection: \(String(describing: error), privacy: .public)")
            return
        }
        attemptFailure = error
        if error is ControlConnectionLost { await stream?.drop() } else { await stream?.close() }
    }

    /// The attempt failed: close what is left, then, for a connection failure, retry from the start
    /// after the next backoff step (`suspend()`/`close()`, a new generation, end the wait;
    /// `networkChanged()` cuts it short). A RESUME that was not possible (`RecoveryFailed`) starts
    /// over at once when it is the first failure since the backoff was reset (it still counts as a
    /// step). The block or session gone: `.blockClosed`. Anything
    /// else (a protocol error, a refusal) would fail the same way again: stop until `reconnect()`.
    /// Parked (the app is in the background): no retry; `unpark()` or `reconnect()` starts over.
    private func failed(_ generation: Int, error: any Error) async {
        guard generation == self.generation else { return }
        let reason = String(describing: error)
        let kind = Self.classify(error)
        log.error("disconnected (\(String(describing: kind), privacy: .public)): \(reason, privacy: .public)")
        trace("disconnected (\(kind)): \(TrikeLog.describe(error))")
        // From here on a late result of this attempt (a `format` reply) is stale.
        invalidate()
        let current = self.generation
        let stream = self.stream
        let control = attemptControl
        self.stream = nil
        liveControl = nil
        attemptControl = nil
        holding = false
        if kind == .blockGone {
            takenOver = false
            state = .blockClosed
            await stream?.close()
            return
        }
        let recoveryFailed = error is RecoveryFailed
        let retrying = kind == .connection && !retryDelays.isEmpty && !isParked
        // A failed RESUME starts over at once, but only as the first failure in a row: a stream that
        // opens and ends at once with every RESUME refused must not loop without a pause.
        let atOnce = recoveryFailed && retryStep == 0
        let delay = retrying && !atOnce ? retryDelays[min(retryStep, retryDelays.count - 1)] : .zero
        if retrying { retryStep += 1 }
        state = .disconnected(reason: reason, retrying: retrying)
        tearingDown = true
        await stream?.close()
        // Only when the control connection is (probably) the broken part: a needless reconnect
        // hands the block back and resizes it, and every resize leaves a prompt redraw, reflowed
        // to the new width, in the server's scrollback.
        // Only that connection: a list refresh may have opened a newer one meanwhile. Not after a
        // failed RESUME: `tryResume` already got a working connection or found it dead (the next
        // `connection()` reconnects), and closing it would end the client the token continues.
        if !recoveryFailed, let control, await Self.controlBroken(error, control) {
            await controls.disconnect(ifCurrent: control)
        }
        tearingDown = false
        guard current == self.generation else { return }
        if retryWhenTornDown {
            log.info("network changed during the teardown: reconnecting now")
            startAttempt()
            return
        }
        guard retrying else { return }
        log.info("retrying in \(delay, privacy: .public)")
        trace("retrying in \(delay)")
        try? await sleep(delay)
        guard current == self.generation else { return }
        startAttempt()
    }

    enum FailureKind: Equatable, CustomStringConvertible {
        /// The connection failed or timed out: worth retrying.
        case connection
        /// The block or its session no longer exists.
        case blockGone
        /// Would fail the same way again.
        case permanent

        var description: String {
            switch self {
            case .connection: "connection"
            case .blockGone: "block gone"
            case .permanent: "permanent"
            }
        }
    }

    nonisolated static func classify(_ error: any Error) -> FailureKind {
        switch error {
        case is ConnectionClosed, is RequestTimedOut, is ControlConnectionLost, is DataStreamEnded, is URLError,
            is CancellationError, is RecoveryFailed, is SeedExpired:
            return .connection
        case let rex as RexError:
            // `not_found` names a block (or window) not in the session; `method_not_found` is not that.
            return rex.code == "not_found" || rex.code == "session_not_found" ? .blockGone : .permanent
        case let rejected as DataRejected:
            switch rejected.code {
            case 0x03: return .blockGone  // stream unavailable: the block closed (no RESUME here)
            case 0x02, 0x04, 0x06: return .connection  // an old connection still counted, a limit, a server failure
            default: return .permanent
            }
        default:
            let domain = (error as NSError).domain
            if domain == NSPOSIXErrorDomain || domain == NSURLErrorDomain || domain == "kNWErrorDomainPOSIX"
                || domain == "kNWErrorDomainDNS" || domain == "kNWErrorDomainTLS"
            {
                return .connection
            }
            return .permanent
        }
    }

    /// disown → resize back if nobody owns the block → close the stream with 1000. The stream is
    /// closed once the give-back is done or `giveBackDeadline` has passed. After a `park()` the
    /// block is already given back (`release` does nothing).
    private func shutDown() async {
        invalidate()
        takenOver = false
        isParked = false
        let stream = self.stream
        self.stream = nil
        liveControl = nil
        attemptControl = nil
        holding = false
        state = .suspended
        let controls = self.controls
        await awaitGiveBack(startGiveBack { await controls.existingControl() })
        await stream?.close()
    }

    /// Starts giving the block back (after any give-back still in flight) on the connection
    /// `control` returns, and records it in `shutdownTask` and in `giveBacks` until it is done.
    private func startGiveBack(_ control: @escaping @Sendable () async -> (any ControlTransport)?) -> Task<Void, Never> {
        shutdownCount += 1
        let id = shutdownCount
        let previous = shutdownTask
        let policy = sizePolicy
        let giveBacks = self.giveBacks
        let blockID = self.blockID
        let owner = ObjectIdentifier(self)
        let task = Task {
            await previous?.value
            do {
                try await policy.release(control: await control())
                self.trace("gave the block back")
            } catch {
                self.log.error("giving the block back failed: \(String(describing: error), privacy: .public)")
                self.trace("giving the block back failed: \(TrikeLog.describe(error))")
            }
            if self.shutdownCount == id { self.shutdownTask = nil }
            giveBacks.finished(blockID: blockID, owner: owner, id: id)
        }
        shutdownTask = task
        giveBacks.register(task, blockID: blockID, owner: owner, id: id)
        return task
    }

    /// Waits for other instances' give-backs of this block still in flight, at most
    /// `giveBackDeadline` (they keep running past it). Returns whether the attempt is still current.
    private func otherGiveBacksDone(_ generation: Int) async -> Bool {
        let others = giveBacks.inFlight(blockID: blockID, except: ObjectIdentifier(self))
        guard !others.isEmpty else { return generation == self.generation }
        log.info("waiting for another page's give-back of this block")
        do {
            try await withDeadline(giveBackDeadline, "previous give-back") {
                for task in others { await task.value }
            }
        } catch {
            log.error("another page's give-back is slow: taking the block without waiting for it")
        }
        return generation == self.generation
    }

    /// Waits for a give-back, at most `giveBackDeadline`: the app has little time in the background.
    private func awaitGiveBack(_ task: Task<Void, Never>) async {
        do {
            try await withDeadline(giveBackDeadline, "give-back") { await task.value }
        } catch {
            log.error("giving the block back is slow: going on without waiting for it")
        }
    }

    /// A line for the rolling log (category `block`): the block's short ID and a fixed phrase.
    private func trace(_ message: String) {
        TrikeLog.log("block", "\(TrikeLog.short(blockID)) \(message)")
    }

    // MARK: errors

    private static func isConnectionError(_ error: any Error) -> Bool {
        error is ConnectionClosed || error is RequestTimedOut || error is ControlConnectionLost
    }

    /// Runs a control request, marking a connection failure as the control side's.
    private func controlSide<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch {
            if error is ConnectionClosed || error is RequestTimedOut { throw ControlConnectionLost(underlying: error) }
            throw error
        }
    }

    /// Whether `failed` should drop the shared control connection.
    private static func controlBroken(_ error: any Error, _ control: (any ControlTransport)?) async -> Bool {
        if error is ControlConnectionLost { return true }
        // A data stream that died without a close frame (0, 1006) no longer gets here: it is resumed,
        // and a failed RESUME skips this (see `tryResume` on adopting a possibly dead connection).
        guard let control else { return false }
        return await control.isClosed
    }

    // MARK: renderer events

    private func handleSize(_ size: GridSize) {
        // A view squeezed to nothing mid-layout (compose box or keyboard animating) is not a grid.
        guard size.columns > 0, size.rows > 0 else { return }
        latestSize = size
        let waiters = sizeWaiters
        sizeWaiters = []
        for waiter in waiters { waiter.resume(returning: size) }
        // Not while taken over: the block is at the other client's size until the user retakes it.
        // Not while parked (given back), nor while a take-over check is in flight: if the block is
        // the Mac's now, a resize would fight it; `ownedAgain` sends the latest size if it is ours.
        let checking = takeOverCheck?.generation == generation
        if let control = liveControl, !takenOver, !isParked, !checking { sizePolicy.sizeChanged(size, control: control) }
    }

    private func resizeFailed(_ error: any Error, control: any ControlTransport) {
        // A resize sent on the connection before a RESUME: the resume sends the grid again.
        guard let live = liveControl, live === control else { return }
        sizeSyncFailed = true
        log.error("resize failed: \(String(describing: error), privacy: .public)")
        guard Self.isConnectionError(error) else { return }
        let generation = self.generation
        Task { await self.abortAttempt(generation, control: control, ControlConnectionLost(underlying: error)) }
    }

    private func handleInput(_ bytes: [UInt8]) {
        let out = filter.filter(bytes)
        if !out.isEmpty { send(out) }
        flushGeneration += 1
        guard let delay = filter.pendingFlushDelay else { return }
        let flushGeneration = self.flushGeneration
        Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, self.flushGeneration == flushGeneration else { return }
            let out = self.filter.flush()
            if !out.isEmpty { self.send(out) }
        }
    }

    /// Serial send queue: one `terminal.write` at a time; bytes queued meanwhile go out together.
    /// Dropped (false) while not connected.
    @discardableResult
    private func send(_ bytes: [UInt8]) -> Bool {
        guard liveControl != nil else { return false }
        outgoing += bytes
        guard !sending else { return true }
        sending = true
        Task { await self.drainOutgoing() }
        return true
    }

    /// Sends `outgoing`, one write at a time.
    ///
    /// The control connection may have closed while the data stream kept working, and been
    /// continued by a reconnect with the token (the live directory reconnects at once). A closed
    /// connection is checked for before each write: the bytes, not sent yet, go out on the
    /// reconnect if it is still our client (`replaceClosedControl`). A write that fails with the
    /// connection closed may have reached the server: those bytes are not sent again, but what is
    /// queued behind them is. A write that times out on a connection still open is ambiguous too:
    /// the queue is dropped and the stream recovered.
    private func drainOutgoing() async {
        defer { sending = false }
        while true {
            guard !splitIncompleteUTF8(outgoing).complete.isEmpty else { return }
            guard let control = liveControl else {
                outgoing = []
                return
            }
            let generation = self.generation
            if await control.isClosed {
                guard await replaceClosedControl(control, generation: generation) else { return }
                continue
            }
            // Anything may have changed during the check: start over with the current state.
            guard generation == self.generation, let live = liveControl, live === control else { continue }
            let (complete, rest) = splitIncompleteUTF8(outgoing)
            guard !complete.isEmpty else { return }
            outgoing = rest
            do {
                _ = try await control.blockRequest(
                    sessionID: sessionID, blockID: blockID, method: "com.superlogical.terminal.write",
                    args: ["data": .string(String(decoding: complete, as: UTF8.self))])
            } catch {
                guard generation == self.generation, let live = liveControl, live === control else {
                    // A write from an earlier attempt, or on the connection before a RESUME:
                    // whatever is queued now belongs to the current one (`invalidate()` dropped
                    // the old queue; a resume refuses input until it is done), so keep sending it.
                    log.error(
                        "terminal.write from an earlier connection failed, \(complete.count) bytes of input lost: \(String(describing: error), privacy: .public)"
                    )
                    continue
                }
                if error is ConnectionClosed, await control.isClosed {
                    log.error(
                        "terminal.write failed with the control connection, \(complete.count) bytes of input may be lost: \(String(describing: error), privacy: .public)"
                    )
                    guard await replaceClosedControl(control, generation: generation) else { return }
                    continue
                }
                let lost = complete.count + outgoing.count
                outgoing = []
                log.error("terminal.write failed, \(lost) bytes of input lost: \(String(describing: error), privacy: .public)")
                // A dead control connection does not end the data stream by itself: end the attempt
                // so it reconnects.
                if Self.isConnectionError(error) {
                    await abortAttempt(generation, control: control, ControlConnectionLost(underlying: error))
                }
                return
            }
        }
    }

    /// `control`, the connection the stream is used with, is closed. If `controls` now hands out a
    /// connection that continued our client (same client ID), the stream goes on with it and true
    /// is returned: the queued input is sent there. Otherwise (a new client: ours ended; or no
    /// connection) the queue is dropped and the stream recovered (RESUME, or a full reopen), and
    /// false is returned. Also true when the state changed meanwhile: the caller looks again.
    private func replaceClosedControl(_ control: any ControlTransport, generation: Int) async -> Bool {
        var failure: any Error = ConnectionClosed(code: 0, reason: nil, underlying: "control connection closed")
        var next: ControlConnection?
        do {
            next = try await controls.connection()
        } catch {
            failure = error
        }
        guard generation == self.generation, let live = liveControl, live === control else { return true }
        if let next, let me = myClientID, next.clientID == me, next.transport !== control {
            log.info("control connection continued by a reconnect: the stream goes on with it")
            let fresh = next.transport
            liveControl = fresh
            attemptControl = fresh
            // A check on the old connection would fail or answer for it. The owner check on the new
            // one counts as a take-over check in flight: grid changes wait for its verdict.
            takeOverCheck = nil
            if !isParked {
                takeOverChecks += 1
                let id = takeOverChecks
                takeOverCheck = (generation, id)
                Task { await self.ownerAfterSwitch(fresh, me: me, generation: generation, check: id) }
            }
            return true
        }
        if next != nil { log.info("control connection is a new client: recovering the stream") }
        outgoing = []
        await abortAttempt(generation, control: control, ControlConnectionLost(underlying: failure))
        return false
    }

    /// After `replaceClosedControl` moved the stream to `control`: the owner check of a continued
    /// client (`ownerOnContinuedClient`), and the take it may call for. It is the take-over check
    /// `check` in flight (`takeOverCheck`) until the owner is known.
    private func ownerAfterSwitch(_ control: any ControlTransport, me: String, generation: Int, check id: Int) async {
        defer { if takeOverCheck?.id == id { takeOverCheck = nil } }
        do {
            let retake = try await ownerOnContinuedClient(control, me: me, generation: generation)
            if takeOverCheck?.id == id { takeOverCheck = nil }
            guard let retake, retake else { return }
            guard generation == self.generation, !isParked else { return }
            if recovering {
                retakeAfterRecovery = true  // the stream ended meanwhile: taken after the RESUME
            } else if let live = liveControl, live === control {
                await retakeAfterPark(control: control, generation: generation)
            }
        } catch {
            await abortAttempt(generation, control: control, error)
        }
    }
}

/// Give-backs in flight, by block ID, across every BlockSession: a new session for the same block
/// waits for the old one's disown and resize back before taking it (the page was closed and opened
/// again quickly), so its `terminal.size` reads the Mac's size and its `own_block` comes after the
/// disown.
@MainActor
final class GiveBacks {
    static let shared = GiveBacks()

    private struct Entry {
        let owner: ObjectIdentifier
        let id: Int
        let task: Task<Void, Never>
    }
    private var entries: [String: [Entry]] = [:]

    init() {}

    func register(_ task: Task<Void, Never>, blockID: String, owner: ObjectIdentifier, id: Int) {
        entries[blockID, default: []].append(Entry(owner: owner, id: id, task: task))
    }

    func finished(blockID: String, owner: ObjectIdentifier, id: Int) {
        entries[blockID]?.removeAll { $0.owner == owner && $0.id == id }
        if entries[blockID]?.isEmpty == true { entries[blockID] = nil }
    }

    /// The give-backs of `blockID` in flight, except those of `owner`.
    func inFlight(blockID: String, except owner: ObjectIdentifier) -> [Task<Void, Never>] {
        (entries[blockID] ?? []).filter { $0.owner != owner }.map(\.task)
    }

    /// Whether any give-back of `blockID` is in flight (tests).
    func isEmpty(blockID: String) -> Bool { entries[blockID] == nil }
}

/// The data stream ended without our asking.
public struct DataStreamEnded: Error, CustomStringConvertible, Sendable, LogDescribable {
    /// The WebSocket close code; 0 when the connection failed without one.
    public let code: Int
    public var description: String { "data connection closed (code \(code))" }
    public var logDescription: String { description }
}

/// A control request failed because the control connection broke (closed or timed out).
struct ControlConnectionLost: Error, CustomStringConvertible, LogDescribable {
    let underlying: any Error
    var description: String { String(describing: underlying) }
    var logDescription: String { "control connection lost: \(TrikeLog.describe(underlying))" }
}

/// RESUME was not possible; the next attempt starts over at once.
struct RecoveryFailed: Error, CustomStringConvertible, LogDescribable {
    let underlying: any Error
    var description: String { String(describing: underlying) }
    var logDescription: String { "recovery failed after \(TrikeLog.describe(underlying))" }
}

/// The seed's paged result was gone (`blob_read` → `not_found`) even after fetching it again: a
/// connection-like failure (the block itself answered `terminal.format`), retried with the backoff
/// rather than taken for the block being gone.
public struct SeedExpired: Error, CustomStringConvertible, Sendable, LogDescribable {
    public let underlying: RexError
    public var description: String { "seed result expired: \(underlying)" }
    public var logDescription: String { "seed result expired" }
}

extension BlockSessionState {
    /// The state's name for a log line: never the disconnect reason (an error's text).
    var logName: String {
        switch self {
        case .idle: "idle"
        case .connecting: "connecting"
        case .sizing: "sizing"
        case .seeding: "seeding"
        case .live: "live"
        case .parked: "parked"
        case .disconnected(_, let retrying): retrying ? "disconnected, retrying" : "disconnected"
        case .suspended: "suspended"
        case .blockClosed: "block closed"
        }
    }
}
