import TrikeClient
import TrikeProtocol

/// One published state of the live directory.
public struct LiveDirectoryUpdate: Sendable {
    public var model: DirectoryModel
    /// This connection's client ID, to tell our own blocks.
    public var clientID: String?
    public var phase: LiveDirectory.Phase
    /// Bumped each time a full sync completes (with its details). While the phase is not `.ready`
    /// or when this changes, the blocked set is adopted quietly (`BlockedWatcher`): blocks already
    /// waiting at (re)connect are not news.
    public var syncGeneration: Int
    /// The first full sync on the current connection has not completed yet: blocked states that
    /// show now were already there at (re)connect.
    public var initialSync: Bool
    /// The latest failure (`.failed`'s error) as `TrikeLog.describe` has it: kind and codes, safe
    /// for a diagnostics report. nil before any.
    public var failureSummary: String? = nil
}

/// Keeps a `DirectoryModel` current over the shared control connection: a full sync on every
/// (re)connect, then events, with structural changes refetched per session (debounced). Runs from
/// `start()` until `stop()`; reconnects by itself (through `Directory`, which continues the client
/// with its token when it can).
///
/// A full sync counts as done (`.ready`, `syncGeneration` bumped) once its layouts and the titles
/// and statuses they asked for are in. Its results are published as they come, with the phase
/// `.syncing` until then: what shows during a sync (a block already blocked at connect) is not news.
///
/// Failures are retried with backoff (`retryDelays`): a connection that never completes a sync or
/// dies within `healthyLifetime`, a failed full sync on a connection that is still up, and a failed
/// layout fetch for one session.
public actor LiveDirectory {
    public enum Phase: Sendable, Equatable {
        case idle
        case connecting
        case syncing
        case ready
        case failed(String)
    }

    public nonisolated let updates: AsyncStream<LiveDirectoryUpdate>
    private let sink: AsyncStream<LiveDirectoryUpdate>.Continuation
    private let controls: any ControlConnecting
    private let sleep: SizePolicy.Sleep
    private let retryDelays: [Duration]
    private let detailsDeadline: Duration
    /// Prefixes this directory's log lines (the app's host tag); may be empty.
    private let logTag: String
    static let layoutDebounce: Duration = .milliseconds(200)
    /// Detail fetches (title + status + process + pwd of a block, or one process / pwd refetch) in
    /// flight at once, across the whole directory.
    static let maxConcurrentDetails = 6
    /// A connection that completed a sync and lived this long was healthy: reconnect at once.
    static let healthyLifetime: Duration = .seconds(5)
    /// How long a full sync waits for the titles and statuses it asked for before it counts as
    /// done; later ones still land in the model.
    static let standardDetailsDeadline: Duration = .seconds(5)
    /// As `BlockSession.standardRetryDelays` (main-actor isolated there).
    static let standardRetryDelays: [Duration] = [.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(15)]

    private var model = DirectoryModel()
    private var phase: Phase = .idle
    private var failureSummary: String?
    private var clientID: String?
    private var syncGeneration = 0
    /// A full sync has completed on the current connection.
    private var connectionSynced = false
    /// The connect loop's backoff wait, which `retryNow()` and `stop()` cut short.
    private var backoffWaiter: (id: Int, continuation: CheckedContinuation<Void, Never>)?
    private var backoffCount = 0
    /// `networkChanged()` came: the connect loop counts its failures from zero again.
    private var backoffReset = false
    private var runner: Task<Void, Never>?
    private var transport: (any ControlTransport)?
    /// The connection whose event stream `stop()` ended (a connection has only one): the next run
    /// replaces it rather than follow it without events.
    private var spentTransport: (any ControlTransport)?
    /// Bumped per connection and by `stop()`: work from an older one is dropped.
    private var generation = 0

    /// The sync rounds under way, in a task of their own so a cancelled caller (a pull to refresh
    /// that went away) cannot fail them.
    private var syncTask: Task<Void, Never>?
    private var syncAgain = false
    /// Failed full syncs in a row on this connection (for the retry backoff).
    private var syncFailures = 0

    /// Session ID → the generation a debounced layout fetch is scheduled for.
    private var layoutScheduled: [String: Int] = [:]
    /// Session ID → the generation a layout retry is waiting for.
    private var layoutRetry: [String: Int] = [:]
    /// Failed layout fetches in a row per session (for the retry backoff).
    private var layoutFailures: [String: Int] = [:]

    /// Detail fetches (`fetchDetails`) under way, by a running number: a full sync waits for the
    /// ones under way when its layouts are in before it counts as done.
    private var detailTasks: [Int: Task<Void, Never>] = [:]
    private var detailTaskCount = 0

    /// Process / pwd refetches waiting for a detail slot (their request not sent yet): another ask
    /// for the same key meanwhile is covered by them.
    private var refetchesWaiting: Set<DirectoryModel.Key> = []

    /// The session of the blocks whose ports are followed (`watchPorts`).
    private var portSession: String?

    private var detailSlots = LiveDirectory.maxConcurrentDetails
    private var detailWaiters: [CheckedContinuation<Void, Never>] = []

    /// `sleep` (debounce, retry waits) defaults to `Task.sleep`; `retryDelays` to 1, 2, 4, 8, 15 s;
    /// `detailsDeadline` to 5 s. `logTag` prefixes the lines this directory writes to `TrikeLog`
    /// (category `lists`): connects, failures, syncs.
    public init(
        controls: any ControlConnecting, sleep: SizePolicy.Sleep? = nil, retryDelays: [Duration]? = nil,
        detailsDeadline: Duration? = nil, logTag: String = ""
    ) {
        self.controls = controls
        self.logTag = logTag
        self.detailsDeadline = detailsDeadline ?? Self.standardDetailsDeadline
        self.sleep = sleep ?? { try await Task.sleep(for: $0) }
        let delays = retryDelays ?? Self.standardRetryDelays
        self.retryDelays = delays.isEmpty ? [.seconds(1)] : delays
        (updates, sink) = AsyncStream.makeStream(of: LiveDirectoryUpdate.self, bufferingPolicy: .bufferingNewest(1))
    }

    public func start() {
        guard runner == nil else { return }
        backoffReset = false
        runner = Task { await self.run() }
    }

    /// Stops following (before the app drops the connection, so this does not reconnect it).
    ///
    /// This ends the connection's event stream for good (it has only one), but leaves the connection
    /// up for its other users. A later `start()` therefore replaces that connection
    /// (`disconnect(ifCurrent:)`) before following again. That closes it with a close frame, which
    /// ends the client on the server (the token cannot continue it), so a `BlockSession` still open
    /// on it must reopen in full. The app always disconnects after `stop()`, so this only matters
    /// to other callers.
    public func stop() {
        if runner != nil { trace("stopped following") }
        runner?.cancel()
        runner = nil
        if let transport { spentTransport = transport }
        generation += 1
        transport = nil
        connectionSynced = false
        phase = .idle
        wakeBackoff()  // the cancelled runner may be waiting in it
        publish()
    }

    /// A full sync on the current connection (pull to refresh); waits for it.
    public func refresh() async {
        guard transport != nil else { return }
        requestSync(generation)
        await syncTask?.value
    }

    /// Retry: while not connected, the connect loop's backoff wait ends now (nothing is replaced);
    /// on a connection, a full sync, waited for (as `refresh()`).
    public func retryNow() async {
        guard transport != nil else {
            wakeBackoff()
            return
        }
        await refresh()
    }

    /// The network came back or changed (`NWPathMonitor`): while not connected, the connect loop's
    /// backoff wait ends now and the backoff starts over from its shortest step. On a connection,
    /// nothing: a connection that died with the old path is noticed by its keepalive.
    public func networkChanged() {
        guard transport == nil, runner != nil else { return }
        backoffReset = true
        wakeBackoff()
    }

    /// Follows the listening ports of exactly `blockIDs` in `sessionID` (the open window's panes;
    /// empty: none): `terminal.ports` once for each block newly followed, then its `ports_changed`
    /// events. Fetched again after every full sync (events may have been missed meanwhile).
    public func watchPorts(sessionID: String, blockIDs: Set<String>) {
        let added = model.watchPorts(blockIDs)
        portSession = blockIDs.isEmpty ? nil : sessionID
        publish()
        guard !added.isEmpty else { return }
        let generation = self.generation
        for blockID in added { startPortsFetch(sessionID, blockID, generation) }
    }

    private func startPortsFetch(_ sessionID: String, _ blockID: String, _ generation: Int) {
        guard generation == self.generation, let transport else { return }
        let base = (transport as? SharedControl)?.base ?? transport
        model.beginFetch(.ports(blockID))
        Task { await self.fetchPorts(sessionID, blockID, base, generation) }
    }

    private func fetchPorts(_ sessionID: String, _ blockID: String, _ base: any ControlTransport, _ generation: Int)
        async
    {
        let args: JSONValue = ["session_id": .string(sessionID), "block_id": .string(blockID), "args": [:]]
        let result = try? await base.requestWithSeq("com.superlogical.terminal.ports", args)
        guard generation == self.generation else { return }
        let effects: [DirectoryModel.Effect]
        if let result {
            effects = model.finishPorts(blockID: blockID, result: result.payload, seq: result.seq)
        } else {
            effects = model.abandonFetch(.ports(blockID))
        }
        publish()
        await perform(effects, generation)
    }

    /// A line for the rolling log (category `lists`), with this directory's tag.
    private func trace(_ message: String) {
        TrikeLog.log("lists", tagged(message))
    }

    private func tagged(_ message: String) -> String {
        logTag.isEmpty ? message : "\(logTag) \(message)"
    }

    private func delay(_ failures: Int) -> Duration {
        retryDelays[min(failures, retryDelays.count - 1)]
    }

    /// The connect loop's wait after `failures` failures in a row; returns the count to go on with.
    /// After a `networkChanged()` (during the wait, or the attempt before it) it starts over: no
    /// wait, or the rest of it skipped, and the count back to zero.
    private func waitAfterFailure(_ failures: Int) async -> Int {
        if !backoffReset { await backoff(delay(failures)) }
        guard backoffReset else { return failures + 1 }
        backoffReset = false
        return 0
    }

    /// The connect loop's wait before its next try; `wakeBackoff()` ends it early.
    private func backoff(_ wait: Duration) async {
        backoffCount += 1
        let id = backoffCount
        let sleep = self.sleep
        guard !Task.isCancelled else { return }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                backoffWaiter = (id, continuation)
                Task {
                    try? await sleep(wait)
                    self.endBackoff(id)
                }
            }
        } onCancel: {
            Task { await self.endBackoff(id) }
        }
    }

    private func endBackoff(_ id: Int) {
        guard let waiter = backoffWaiter, waiter.id == id else { return }
        backoffWaiter = nil
        waiter.continuation.resume()
    }

    private func wakeBackoff() {
        guard let waiter = backoffWaiter else { return }
        backoffWaiter = nil
        waiter.continuation.resume()
    }

    // MARK: connection

    private func run() async {
        var failures = 0
        while !Task.isCancelled {
            phase = .connecting
            publish()
            let connection: ControlConnection
            do {
                connection = try await controls.connection()
            } catch {
                if Task.isCancelled { return }
                phase = .failed(String(describing: error))
                failureSummary = TrikeLog.describe(error)
                publish()
                trace("connect failed (\(failures + 1) in a row): \(TrikeLog.describe(error))")
                failures = await waitAfterFailure(failures)
                continue
            }
            if Task.isCancelled { return }
            if let spent = spentTransport {
                spentTransport = nil
                if spent === connection.transport {
                    await controls.disconnect(ifCurrent: spent)
                    continue
                }
            }
            generation += 1
            let generation = self.generation
            let syncsBefore = syncGeneration
            let opened = ContinuousClock.now
            transport = connection.transport
            backoffReset = false  // a network change while connecting is moot now
            clientID = connection.clientID
            connectionSynced = false
            model.resetConnection()
            syncFailures = 0
            layoutScheduled = [:]
            layoutRetry = [:]
            layoutFailures = [:]
            refetchesWaiting = []  // an older connection's waiting refetches give up on their own
            let events = connection.transport.eventStream
            let consumer = Task {
                guard let events else { return }
                for await event in events { await self.handle(event, generation) }
            }
            requestSync(generation)
            await withTaskCancellationHandler {
                await consumer.value
            } onCancel: {
                consumer.cancel()
            }
            if events == nil {
                // No events (a transport without them): wait for the connection to close.
                while !Task.isCancelled, !(await connection.transport.isClosed) {
                    try? await sleep(.seconds(5))
                }
            }
            if Task.isCancelled { return }
            trace("events ended: reconnecting")
            if generation == self.generation {
                transport = nil  // ended: `retryNow()` now cuts the backoff short
                connectionSynced = false
            }
            if !(await connection.transport.isClosed) {
                // The events ended but the connection is up: its one stream is spent, so replace it.
                await controls.disconnect(ifCurrent: connection.transport)
            }
            // Reconnect (and sync again); at once only after a healthy connection.
            if syncGeneration > syncsBefore, ContinuousClock.now - opened >= Self.healthyLifetime {
                failures = 0
            } else {
                failures = await waitAfterFailure(failures)
            }
        }
    }

    // MARK: full sync

    /// Asks for a full sync of the current connection; a request while one is under way runs another
    /// round after it (always on the then-current connection).
    private func requestSync(_ generation: Int) {
        guard generation == self.generation, transport != nil else { return }
        syncAgain = true
        if syncTask == nil { syncTask = Task { await self.syncLoop() } }
    }

    private func syncLoop() async {
        while syncAgain {
            syncAgain = false
            guard let transport else { break }
            let generation = self.generation
            if !(await syncRound(generation, transport)), generation == self.generation {
                syncAgain = false  // the scheduled retry covers any request made meanwhile
                scheduleSyncRetry(generation, transport)
            }
        }
        syncTask = nil
    }

    private func scheduleSyncRetry(_ generation: Int, _ transport: any ControlTransport) {
        let wait = delay(syncFailures)
        syncFailures += 1
        let sleep = self.sleep
        Task {
            try? await sleep(wait)
            await self.retrySync(generation, transport)
        }
    }

    private func retrySync(_ generation: Int, _ transport: any ControlTransport) async {
        guard generation == self.generation, !(await transport.isClosed) else { return }
        requestSync(generation)
    }

    /// One full sync; false if it failed on the current connection.
    private func syncRound(_ generation: Int, _ transport: any ControlTransport) async -> Bool {
        phase = .syncing
        publish()
        model.beginFullSync()
        model.beginFetch(.sessions)
        let list: JSONValue
        let seq: Int
        do {
            (list, seq) = try await transport.requestWithSeq("session.list", [:])
        } catch {
            guard generation == self.generation else { return true }
            await perform(model.abandonFetch(.sessions), generation)
            phase = .failed(String(describing: error))
            failureSummary = TrikeLog.describe(error)
            publish()
            trace("full sync failed: \(TrikeLog.describe(error))")
            return false
        }
        guard generation == self.generation else { return true }
        // Every layout is fetched below anyway; other effects (from held events) still run.
        let effects = model.finishSessions(list, seq: seq).filter {
            if case .refetchLayout = $0 { return false }
            return true
        }
        publish()
        await perform(effects, generation)
        for sessionID in model.sessionOrder {
            await fetchLayout(sessionID, generation)
            guard generation == self.generation else { return true }
        }
        // The titles and statuses those layouts asked for are part of the sync: the phase stays
        // `.syncing` until they are in (at most `detailsDeadline`; slower ones land later), so a
        // block already blocked at connect is adopted quietly. Events are handled meanwhile
        // (actor reentrancy).
        let details = Array(detailTasks.values)
        if !details.isEmpty {
            _ = try? await withDeadline(detailsDeadline, "full sync details") {
                for task in details { await task.value }
            }
        }
        guard generation == self.generation else { return true }
        syncFailures = 0
        syncGeneration += 1
        if let portSession {
            for blockID in model.portWatch { startPortsFetch(portSession, blockID, generation) }
        }
        let first = !connectionSynced
        connectionSynced = true
        phase = .ready
        publish()
        if first {
            trace("lists ready: \(model.sessionOrder.count) sessions")
        } else {
            TrikeLog.detail("lists", tagged("full sync done: \(model.sessionOrder.count) sessions"))
        }
        return true
    }

    // MARK: layouts

    private func fetchLayout(_ sessionID: String, _ generation: Int) async {
        guard generation == self.generation, let transport else { return }
        model.beginFetch(.layout(sessionID))
        do {
            let args: JSONValue = ["session_id": .string(sessionID)]
            let (blocks, blocksSeq) = try await transport.requestWithSeq("session.list_blocks", args)
            let (view, viewSeq) = try await transport.requestWithSeq("session.view", args)
            guard generation == self.generation else { return }
            layoutFailures[sessionID] = nil
            let effects = model.finishLayout(
                sessionID: sessionID, view: view, blocks: blocks, seq: min(blocksSeq, viewSeq))
            publish()
            await perform(effects, generation)
        } catch {
            guard generation == self.generation else { return }
            if let rex = error as? RexError, rex.code == "session_not_found" || rex.code == "not_found" {
                _ = model.abandonFetch(.layout(sessionID))
                model.removeSession(sessionID)
                publish()
            } else {
                await perform(model.abandonFetch(.layout(sessionID)), generation)
                scheduleLayoutRetry(sessionID, generation)
            }
        }
    }

    /// One `fetchLayout` per session per debounce window, however many events asked for it.
    private func scheduleLayout(_ sessionID: String, _ generation: Int) {
        guard generation == self.generation, layoutScheduled[sessionID] != generation else { return }
        layoutScheduled[sessionID] = generation
        let sleep = self.sleep
        Task {
            try? await sleep(Self.layoutDebounce)
            await self.runScheduledLayout(sessionID, generation)
        }
    }

    private func runScheduledLayout(_ sessionID: String, _ generation: Int) async {
        if layoutScheduled[sessionID] == generation { layoutScheduled[sessionID] = nil }
        await fetchLayout(sessionID, generation)
    }

    /// A failed layout fetch: fetch it again after a backoff (one retry waiting per session).
    private func scheduleLayoutRetry(_ sessionID: String, _ generation: Int) {
        guard layoutRetry[sessionID] != generation, model.sessionOrder.contains(sessionID) else { return }
        layoutRetry[sessionID] = generation
        let failures = layoutFailures[sessionID, default: 0]
        layoutFailures[sessionID] = failures + 1
        let wait = delay(failures)
        let sleep = self.sleep
        Task {
            try? await sleep(wait)
            self.runLayoutRetry(sessionID, generation)
        }
    }

    private func runLayoutRetry(_ sessionID: String, _ generation: Int) {
        if layoutRetry[sessionID] == generation { layoutRetry[sessionID] = nil }
        guard model.sessionOrder.contains(sessionID) else { return }  // the session is gone
        scheduleLayout(sessionID, generation)
    }

    // MARK: details

    /// Titles, statuses, processes and working directories of new blocks, at most
    /// `maxConcurrentDetails` at a time overall. Sent on the connection underneath `SharedControl`:
    /// a slow answer must not drop the shared connection.
    private func fetchDetails(_ sessionID: String, _ blockIDs: [String], _ generation: Int) async {
        guard generation == self.generation, let transport else { return }
        let base = (transport as? SharedControl)?.base ?? transport
        await withTaskGroup(of: Void.self) { group in
            for blockID in blockIDs {
                group.addTask { await self.fetchDetail(sessionID, blockID, base, generation) }
            }
        }
    }

    private func fetchDetail(_ sessionID: String, _ blockID: String, _ base: any ControlTransport, _ generation: Int)
        async
    {
        guard generation == self.generation else { return }
        await acquireDetailSlot()
        defer { releaseDetailSlot() }
        guard generation == self.generation else { return }
        let args: JSONValue = ["session_id": .string(sessionID), "block_id": .string(blockID), "args": [:]]
        model.beginFetch(.title(blockID))
        model.beginFetch(.status(blockID))
        model.beginFetch(.process(blockID))
        model.beginFetch(.pwd(blockID))
        async let title = try? base.requestWithSeq("com.superlogical.terminal.title", args)
        async let status = try? base.requestWithSeq("com.superlogical.terminal.program_status", args)
        // Best-effort: a failure leaves the field as it was (nil for a new block).
        async let process = try? base.requestWithSeq("com.superlogical.terminal.process", args)
        async let pwd = try? base.requestWithSeq("com.superlogical.terminal.pwd", args)
        let (titleResult, statusResult, processResult, pwdResult) = await (title, status, process, pwd)
        guard generation == self.generation else { return }
        var effects: [DirectoryModel.Effect] = []
        if let titleResult {
            effects += model.finishTitle(
                blockID: blockID, title: titleResult.payload["title"]?.stringValue, seq: titleResult.seq)
        } else {
            effects += model.abandonFetch(.title(blockID))
        }
        if let statusResult {
            effects += model.finishStatus(blockID: blockID, records: statusResult.payload, seq: statusResult.seq)
        } else {
            effects += model.abandonFetch(.status(blockID))
        }
        if let processResult {
            effects += model.finishProcess(blockID: blockID, result: processResult.payload, seq: processResult.seq)
        } else {
            effects += model.abandonFetch(.process(blockID))
        }
        if let pwdResult {
            effects += model.finishPwd(blockID: blockID, result: pwdResult.payload, seq: pwdResult.seq)
        } else {
            effects += model.abandonFetch(.pwd(blockID))
        }
        publish()
        await perform(effects, generation)
    }

    /// A `process_changed` / `pwd_changed` refetch of one block, in a detail slot. The hold begins
    /// at once (`perform`), so events meanwhile wait for this result instead of asking again.
    private func refetch(_ key: DirectoryModel.Key, _ sessionID: String, _ blockID: String, _ generation: Int) async {
        let method: String
        switch key {
        case .process: method = "com.superlogical.terminal.process"
        case .pwd: method = "com.superlogical.terminal.pwd"
        default: return
        }
        await acquireDetailSlot()
        defer { releaseDetailSlot() }
        guard generation == self.generation else { return }
        refetchesWaiting.remove(key)
        guard let transport, model.containsBlock(blockID) else {
            _ = model.abandonFetch(key)  // the connection ended or the block is gone: nothing to fetch
            return
        }
        let base = (transport as? SharedControl)?.base ?? transport
        let args: JSONValue = ["session_id": .string(sessionID), "block_id": .string(blockID), "args": [:]]
        let result = try? await base.requestWithSeq(method, args)
        guard generation == self.generation else { return }
        var effects: [DirectoryModel.Effect]
        switch (key, result) {
        case (.process, let result?): effects = model.finishProcess(blockID: blockID, result: result.payload, seq: result.seq)
        case (.pwd, let result?): effects = model.finishPwd(blockID: blockID, result: result.payload, seq: result.seq)
        default: effects = model.abandonFetch(key)
        }
        publish()
        await perform(effects, generation)
    }

    private func acquireDetailSlot() async {
        if detailSlots > 0 {
            detailSlots -= 1
            return
        }
        await withCheckedContinuation { detailWaiters.append($0) }
    }

    /// Hands the slot to the next waiter, else frees it.
    private func releaseDetailSlot() {
        if detailWaiters.isEmpty {
            detailSlots += 1
        } else {
            detailWaiters.removeFirst().resume()
        }
    }

    // MARK: events

    private func handle(_ event: JSONValue, _ generation: Int) async {
        guard generation == self.generation else { return }
        let effects = model.apply(event: event)
        publish()
        await perform(effects, generation)
    }

    private func perform(_ effects: [DirectoryModel.Effect], _ generation: Int) async {
        for effect in effects {
            switch effect {
            case .resync:
                requestSync(generation)
            case .refetchLayout(let sessionID):
                scheduleLayout(sessionID, generation)
            case .fetchDetails(let sessionID, let blockIDs):
                let id = detailTaskCount
                detailTaskCount += 1
                // Isolated to this actor: it cannot start (and remove itself) before it is stored.
                detailTasks[id] = Task {
                    await self.fetchDetails(sessionID, blockIDs, generation)
                    self.detailTasks[id] = nil
                }
            case .fetchProcess(let sessionID, let blockID):
                startRefetch(.process(blockID), sessionID, blockID, generation)
            case .fetchPwd(let sessionID, let blockID):
                startRefetch(.pwd(blockID), sessionID, blockID, generation)
            }
        }
    }

    private func startRefetch(_ key: DirectoryModel.Key, _ sessionID: String, _ blockID: String, _ generation: Int) {
        guard generation == self.generation, transport != nil, refetchesWaiting.insert(key).inserted else { return }
        model.beginFetch(key)
        Task { await self.refetch(key, sessionID, blockID, generation) }
    }

    private func publish() {
        sink.yield(
            LiveDirectoryUpdate(
                model: model, clientID: clientID, phase: phase, syncGeneration: syncGeneration,
                initialSync: !connectionSynced, failureSummary: failureSummary))
    }
}
