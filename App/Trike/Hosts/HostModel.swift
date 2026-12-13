import Foundation
import Observation
import TrikeClient
import TrikeProtocol
import TrikeSession

/// The host store keeps its JSON in the app's defaults.
extension UserDefaults: @retroactive KeyValueBox {}

/// One Rex host: its control connection (`Directory`), its live lists (`LiveDirectory`), the
/// attention judgment for its blocks, and the block actions that go to it. `AppModel` owns one
/// per host, and holds the app-wide state (selection, toasts, scene phase).
@MainActor
@Observable
final class HostModel: Identifiable {
    /// The host's connection as the host header shows it.
    enum ConnectionState: Equatable {
        case connecting
        case online
        case offline(String)
        /// Disconnected by hand (`monitored` is false): the cached lists stay, without statuses.
        case disconnected
    }

    let id: UUID
    /// The saved host. `AppModel` changes it (`rename`, `disconnect`, `reconnect`) and persists it.
    private(set) var host: Host
    /// Not saved (the DEBUG launch's "Debug" host).
    var isTemporary = false
    /// News: blocks with a new request for the user (empty when there is none, or the update was
    /// quiet). Called after every update of the lists, so `AppModel` can also drop a banner whose
    /// block no longer needs the user.
    @ObservationIgnored var onAttention: ((HostModel, [String]) -> Void)?
    /// Windows where a pane has just become done, blocked or error (for the unread marks). Called
    /// after every update of loaded lists, with or without news; `quiet` as for `onAttention` (the
    /// connection's first sync or a new one: the change may be old news).
    @ObservationIgnored var onWindowNews: ((HostModel, [WindowNews], _ quiet: Bool) -> Void)?
    /// A message for the app's toast (the result of a block action).
    @ObservationIgnored var onToast: ((AppModel.Toast) -> Void)?

    private(set) var listPhase: LiveDirectory.Phase = .idle
    /// The directory has shown data at least once (after that, re-syncs keep the lists on screen).
    private(set) var listsLoaded = false
    /// The last failure since the directory was last ready: before the first load the error row
    /// stays up while the next attempt runs.
    private(set) var listFailure: String?
    /// `listFailure`'s error as `TrikeLog.describe` has it (kind and codes only): what a
    /// diagnostics report says. Never shown; not observed.
    @ObservationIgnored private(set) var listFailureSummary: String?
    /// `firstLoadGrace` has passed since the host first started connecting: before the first load,
    /// failures show only after it (at launch the VPN tunnel often needs a few seconds).
    private(set) var firstLoadGraceOver = false
    static let firstLoadGrace: Duration = .seconds(10)
    /// The session a "+" is creating a window in (one at a time per host).
    private(set) var creatingIn: String?
    /// The window a split is being made in (one at a time per host).
    private(set) var splittingIn: String?
    /// A New Session is being created.
    private(set) var creatingSession = false
    /// The control connection's latest ping round trip (`measureRoundTrip()`); nil while not
    /// connected or when the ping went unanswered. Shown for `.system` hosts.
    private(set) var roundTrip: Duration?

    /// The sessions as the live directory has them.
    private var allSessions: [SessionSummary] = []
    /// Every session's windows (`windows(in:)`), rebuilt once per update of the lists (and when the
    /// host is disconnected or reconnected, which drops or restores the statuses), so the list does
    /// not recompute them on every render.
    private(set) var windowsBySession: [String: [WindowSummary]] = [:]
    /// The live directory's latest model. Observed: views that read `blocks(in:)` / `block(_:)`
    /// re-render on every update.
    private var model = DirectoryModel()
    @ObservationIgnored private var clientID: String?
    @ObservationIgnored private var lastSyncGeneration = 0
    @ObservationIgnored private var attention = AttentionLedger()
    /// Each pane's state at the last update, by block ID. Kept across a disconnect, so a
    /// reconnect brings news only for panes that changed.
    @ObservationIgnored private var paneStates: [String: ProgramState] = [:]

    /// A pane of the window became done, blocked or error.
    struct WindowNews {
        let sessionID: String
        let windowID: String
        /// Rex's time of the change (`BlockStatus.updatedAt`, the latest among the window's panes
        /// with news); nil when none has one.
        let at: Date?
    }

    /// The host's shared control connection (the lists and its terminals).
    let directory: Directory
    private let live: LiveDirectory
    /// Where the host is, asked for on every connect (the tailnet proxy port can change).
    private let endpoint: @Sendable () async throws -> ServerEndpoint
    /// `shutdown()` ran: the host was removed or replaced, and nothing may connect it again.
    @ObservationIgnored private var isShutDown = false
    /// Applies `live`'s updates on the main actor.
    @ObservationIgnored private var liveTask: Task<Void, Never>?
    /// Sets `firstLoadGraceOver` once `firstLoadGrace` has passed; started once, on the first `start()`.
    @ObservationIgnored private var graceTimer: Task<Void, Never>?
    /// Each closed block's grid size before the close, for the give-back after an undo.
    @ObservationIgnored private var closedSizes: [String: GridSize] = [:]
    static let newBlockWait: Duration = .seconds(5)

    /// The host in log lines: "h:" and the last 8 characters of its local ID (never its name or
    /// address). The diagnostics report lists each host with its tag.
    let logTag: String

    init(host: Host, endpoint: @escaping @Sendable () async throws -> ServerEndpoint) {
        id = host.id
        self.host = host
        self.endpoint = endpoint
        let logTag = Self.logTag(host.id)
        self.logTag = logTag
        let directory = Directory(
            connector: { token in
                try await AppModel.connect(to: try await endpoint(), reconnectToken: token, logTag: logTag)
            }, logTag: logTag)
        self.directory = directory
        let live = LiveDirectory(controls: directory, logTag: logTag)
        self.live = live
        // For the live directory's whole life: cancelling the loop would end `updates` for good
        // (an AsyncStream finishes when its consumer is cancelled), so a stop/start keeps it.
        liveTask = Task { [weak self] in
            for await update in live.updates {
                guard !Task.isCancelled else { return }
                self?.apply(update)
            }
        }
    }

    nonisolated static func logTag(_ id: UUID) -> String {
        "h:" + TrikeLog.short(id.uuidString.lowercased())
    }

    // MARK: connection

    var connectionState: ConnectionState {
        guard host.monitored else { return .disconnected }
        switch listPhase {
        case .ready, .syncing: return .online
        case .idle, .connecting: return .connecting
        case .failed(let reason): return listsLoaded || firstLoadGraceOver ? .offline(reason) : .connecting
        }
    }

    /// Follows the host (connects and keeps the lists live), when it is monitored. Also the
    /// foreground's restart after the grace period ran out.
    func start() async {
        guard host.monitored else { return }
        if graceTimer == nil, !firstLoadGraceOver {
            graceTimer = Task { [weak self] in
                try? await Task.sleep(for: Self.firstLoadGrace)
                guard !Task.isCancelled else { return }
                self?.firstLoadGraceOver = true
            }
        }
        await live.start()
    }

    /// Stops following, then closes the control connection with a close frame (the client ends;
    /// the next connect is a new one). Stopping first keeps the live directory from reconnecting it.
    /// The port forwards stop before that, while their blocks can still be closed.
    func stop() async {
        await stopTunnels()
        await live.stop()
        await directory.disconnect()
    }

    /// For good (the host was removed or replaced).
    func shutdown() async {
        isShutDown = true
        graceTimer?.cancel()
        await stop()
        liveTask?.cancel()
        liveTask = nil
    }

    /// The network came back or changed: a live directory that is not connected tries now.
    func networkChanged() async {
        await live.networkChanged()
    }

    /// Pings over the open control connection (never connects it) and keeps the round trip in
    /// `roundTrip` (nil when not connected or unanswered). The keepalive pings only after a quiet
    /// spell, so a busy connection would otherwise have no reading.
    func measureRoundTrip() async {
        let value = await directory.existingControl()?.measureRoundTrip()
        if roundTrip != value { roundTrip = value }
    }

    /// The route under the connection was repaired (the built-in node's proxy restarted, or the
    /// node was rebuilt): a control connection that no longer answers a ping is dropped (keeping
    /// the reconnect token) and the live directory reconnects now, instead of after the
    /// keepalive gives up. A connection that still answers is left alone.
    func routeReset() async {
        guard !isShutDown, host.monitored else { return }
        if let control = await directory.existingControl(), await control.measureRoundTrip() == nil {
            await directory.disconnect(ifCurrent: control)
        }
        await live.networkChanged()
    }

    /// Pull to refresh / retry: a full sync on the current connection (waited for); while not
    /// connected, the next connect attempt starts now instead of at the end of its backoff.
    func refresh() async {
        await live.retryNow()
    }

    /// A manual disconnect (`AppModel.disconnect(_:)` persists it): the lists stay as cached.
    func disconnect() async {
        TrikeLog.log("host", "\(logTag) disconnected by the user")
        host.monitored = false
        refreshWindows()
        attention = AttentionLedger()
        await stop()
    }

    /// Undoes `disconnect()` (`AppModel.reconnect(_:)` persists it).
    func reconnect() async {
        TrikeLog.log("host", "\(logTag) reconnected by the user")
        host.monitored = true
        refreshWindows()
        await start()
    }

    /// A new name (the connection is unchanged).
    func rename(_ name: String) {
        host.name = name
    }

    // MARK: lists

    /// The sessions; without status counts while disconnected (cached statuses would be stale).
    var sessions: [SessionSummary] {
        guard !host.monitored else { return allSessions }
        return allSessions.map { SessionSummary(id: $0.id, label: $0.label, terminalCount: $0.terminalCount) }
    }

    func blocks(in sessionID: String) -> [BlockSummary] {
        let blocks = model.blocks(sessionID: sessionID, me: clientID)
        return host.monitored ? blocks : blocks.map(Self.withoutStatus)
    }

    func block(_ id: String) -> BlockSummary? {
        guard let block = model.block(id: id, me: clientID) else { return nil }
        return host.monitored ? block : Self.withoutStatus(block)
    }

    /// The session's windows in Rex's order, each with its terminal panes; without statuses while
    /// disconnected.
    func windows(in sessionID: String) -> [WindowSummary] {
        windowsBySession[sessionID] ?? []
    }

    func window(_ id: String, in sessionID: String) -> WindowSummary? {
        windowsBySession[sessionID]?.first { $0.id == id }
    }

    /// Rebuilds `windowsBySession` from the current model. Only the sessions whose windows changed
    /// get new arrays, and the property is assigned once, only when something changed.
    private func refreshWindows() {
        var next = windowsBySession.filter { id, _ in allSessions.contains { $0.id == id } }
        for session in allSessions {
            var windows = model.windows(sessionID: session.id, me: clientID)
            if !host.monitored { windows = windows.map(Self.withoutStatus) }
            if next[session.id] != windows { next[session.id] = windows }
        }
        if next != windowsBySession { windowsBySession = next }
    }

    private static func withoutStatus(_ window: WindowSummary) -> WindowSummary {
        WindowSummary(
            id: window.id, sessionID: window.sessionID, label: window.label, layout: window.layout,
            focusedBlockID: window.focusedBlockID, panes: window.panes.map(withoutStatus))
    }

    /// The block with its status left out (a disconnected host's statuses are stale).
    private static func withoutStatus(_ block: BlockSummary) -> BlockSummary {
        block.withStatus(nil)
    }

    private func apply(_ update: LiveDirectoryUpdate) {
        clientID = update.clientID
        model = update.model
        if listPhase != update.phase { listPhase = update.phase }
        switch update.phase {
        case .failed(let reason):
            if listFailure != reason { listFailure = reason }
            listFailureSummary = update.failureSummary
        case .ready:
            if listFailure != nil { listFailure = nil }
            listFailureSummary = nil
        default: break
        }
        var sessions = model.sessions()
        #if DEBUG
            // Screenshots: only the fixture sessions (`TRIKE_DEBUG_SESSIONS`), never the user's own.
            if isTemporary, let labels = DebugLaunch.current.sessions {
                sessions = sessions.filter { labels.contains($0.label) }
            }
        #endif
        if sessions != allSessions { allSessions = sessions }
        refreshWindows()
        if model.hasLoaded, !listsLoaded { listsLoaded = true }
        // Requests that show during the connection's first sync (blocks already waiting at
        // connect) or with a new sync are adopted quietly; any other is news.
        let quiet = update.initialSync || update.syncGeneration != lastSyncGeneration
        lastSyncGeneration = update.syncGeneration
        guard host.monitored else { return }
        var statuses: [String: BlockStatus] = [:]
        for session in sessions {
            for block in model.blocks(sessionID: session.id, me: clientID) {
                if let status = block.status { statuses[block.id] = status }
            }
        }
        // Absent blocks (idle, or gone) settle only against a complete, current model.
        let complete = model.hasLoaded && update.phase == .ready
        let raised = attention.observe(statuses, complete: complete).raised
        onAttention?(self, quiet ? [] : raised)
        if model.hasLoaded { onWindowNews?(self, windowNews(complete: complete), quiet) }
    }

    /// The windows where any pane changed to done, blocked or error since the last update (a pane
    /// going idle brings none, whatever its neighbours show); records every pane's state for the
    /// next one. A pane missing from the lists is forgotten only against a complete, current model.
    private func windowNews(complete: Bool) -> [WindowNews] {
        var news: [WindowNews] = []
        var listed: Set<String> = []
        for (sessionID, windows) in windowsBySession {
            for window in windows {
                var hasNews = false
                var latest: Date?
                for pane in window.panes {
                    listed.insert(pane.id)
                    let state = pane.status?.state ?? .idle
                    let before = paneStates.updateValue(state, forKey: pane.id)
                    guard state != before, state == .done || state == .blocked || state == .error else { continue }
                    hasNews = true
                    if let date = pane.status?.updatedAt { latest = max(latest ?? date, date) }
                }
                if hasNews { news.append(WindowNews(sessionID: sessionID, windowID: window.id, at: latest)) }
            }
        }
        if complete { paneStates = paneStates.filter { listed.contains($0.key) } }
        return news
    }

    // MARK: block actions

    /// The shared control connection, attached to `sessionID` (idempotent: methods naming a
    /// session may require the attachment).
    private func control(attachedTo sessionID: String) async throws -> any ControlTransport {
        let control = try await availableControl()
        _ = try await control.request("session.attach", ["session_id": .string(sessionID)])
        return control
    }

    /// What an upload into a terminal of `sessionID` goes through: the shared control connection
    /// (attached to the session) for `upload_begin`, and the host's endpoint now (with the tailnet
    /// proxy, whose port can change) for the data streams.
    func uploadRoute(sessionID: String) async throws -> (any ControlTransport, ServerEndpoint) {
        let control = try await control(attachedTo: sessionID)
        return (control, try await endpoint())
    }

    /// The name of the program in the foreground of a terminal right now (`terminal.process`: its
    /// script, argv0 or name), for a question that names it; nil if it is not known within
    /// `deadline` (or the call fails). The `shell` that `ProgramIdentity` falls back to counts as
    /// unknown.
    func foregroundProgram(sessionID: String, blockID: String, within deadline: Duration) async -> String? {
        let lookup = Task { @MainActor [weak self] () -> String? in
            guard let self, let control = try? await availableControl(),
                let result = try? await control.blockRequest(
                    sessionID: sessionID, blockID: blockID, method: "com.superlogical.terminal.process")
            else { return nil }
            let program = ProgramIdentity.identify(statusApp: nil, process: result, title: nil)
            return program.kind == .shell && program.name == "shell" ? nil : program.name
        }
        // Whichever comes first: the answer, or the deadline (a call that ignores cancellation
        // is left to finish on its own).
        let once = Once()
        return await withCheckedContinuation { continuation in
            Task { @MainActor in
                let name = await lookup.value
                if once.claim() { continuation.resume(returning: name) }
            }
            Task { @MainActor in
                try? await Task.sleep(for: deadline)
                if once.claim() {
                    lookup.cancel()
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    /// True the first time only.
    private final class Once {
        private var claimed = false
        func claim() -> Bool {
            defer { claimed = true }
            return !claimed
        }
    }

    /// The shared control connection, unless the host is disconnected or shut down: an action must
    /// not quietly connect it again (`Directory.control()` would).
    private func availableControl() async throws -> any ControlTransport {
        guard !isShutDown, host.monitored else { throw HostUnavailable() }
        return try await directory.control()
    }

    private struct HostUnavailable: Error, CustomStringConvertible {
        var description: String { String(localized: "Host disconnected") }
    }

    /// The first line of an error, cut to fit a toast; the server's own message for a `RexError`.
    static func describe(_ error: any Error) -> String {
        let text = (error as? RexError).map { $0.message.isEmpty ? $0.code : $0.message } ?? String(describing: error)
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        return line.count > 60 ? String(line.prefix(60)) + "…" : line
    }

    /// The layout of one new shell, for `session.create`, `session.new_window` and `session.new_split`.
    private static let shellLayout: JSONValue = ["block": ["flavor": "com.superlogical.terminal.shell"]]

    /// "+" / New Tab: a new window with one shell in `sessionID` (the Mac's active window stays).
    /// `created` runs once Rex made it; then this waits until the live directory lists the block
    /// (at most `newBlockWait`) and returns it, or a placeholder after that. Nil if nothing was
    /// created or there is no block to open.
    func newWindow(in sessionID: String, created: () -> Void) async -> BlockSummary? {
        guard creatingIn == nil else { return nil }
        creatingIn = sessionID
        defer { creatingIn = nil }
        let blockID: String
        let windowID: String?
        do {
            let control = try await control(attachedTo: sessionID)
            let result = try await control.request(
                "session.new_window",
                [
                    "session_id": .string(sessionID),
                    "layout": Self.shellLayout,
                    "focus": false,
                    "idempotency_key": .string(UUID().uuidString),
                ])
            guard let id = result["block_ids"]?.arrayValue?.first?.stringValue else {
                onToast?(AppModel.Toast(text: String(localized: "New tab created")))
                return nil
            }
            blockID = id
            windowID = result["window_id"]?.stringValue
        } catch {
            onToast?(AppModel.Toast(text: String(localized: "Couldn't create the tab: \(Self.describe(error))")))
            return nil
        }
        created()
        let clock = ContinuousClock()
        let deadline = clock.now + Self.newBlockWait
        while model.block(id: blockID, me: clientID) == nil, clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        return model.block(id: blockID, me: clientID)
            ?? BlockSummary(id: blockID, sessionID: sessionID, label: "shell", owner: .none, windowID: windowID)
    }

    /// Closes `block` and ends its program, undoably (Rex holds it for about a minute). The caller
    /// (`AppModel.closeBlock`) has closed an open terminal page for it first.
    /// Returns whether Rex closed it.
    @discardableResult
    func closeBlock(_ block: BlockSummary) async -> Bool {
        do {
            let control = try await control(attachedTo: block.sessionID)
            // For the give-back after an undo (best-effort). After a give-back still in flight
            // this may read the phone's size instead of the Mac's.
            if let size = try? await control.blockRequest(
                sessionID: block.sessionID, blockID: block.id, method: "com.superlogical.terminal.size"),
                let grid = GridSize(sizeResult: size)
            {
                if closedSizes.count >= 20 { closedSizes.removeAll() }
                closedSizes[block.id] = grid
            }
            _ = try await control.request(
                "block.close",
                ["session_id": .string(block.sessionID), "block_id": .string(block.id), "undoable": true])
            // Only a block in a window is held for an undo (a detached or still starting one closes
            // at once, and `client.undo_close` would reopen an older close instead).
            onToast?(AppModel.Toast(text: String(localized: "Pane closed"), undoHostID: block.windowID != nil ? id : nil))
            return true
        } catch {
            onToast?(AppModel.Toast(text: String(localized: "Couldn't close: \(Self.describe(error))")))
            return false
        }
    }

    /// Undo: reopens this client's newest undoable close (`client.undo_close`, no arguments): a
    /// pane, or a whole window. What comes back is owned by this client; as no page shows it, it is
    /// given back. `shown` names the blocks an open terminal page on this host shows (kept); it is
    /// asked right before the give-back, as the page may change while the undo is in flight.
    func undoClose(keeping shown: @MainActor () -> Set<String>) async {
        // Disconnected or removed since the close: nothing to undo on (and no reconnect for it).
        guard !isShutDown, host.monitored else { return }
        let result: JSONValue
        let control: any ControlTransport
        do {
            control = try await availableControl()
            result = try await control.request("client.undo_close", [:])
        } catch {
            onToast?(AppModel.Toast(text: String(localized: "Couldn't undo: \(Self.describe(error))")))
            return
        }
        guard let sessionID = result["session_id"]?.stringValue else { return }
        var blockIDs: [String] = []
        if let blockID = result["block_id"]?.stringValue { blockIDs.append(blockID) }
        if let windowID = result["window_id"]?.stringValue {
            // A reopened window: every block in it came back as this client's. (A reopened pane's
            // window holds other blocks too, owned by whoever had them: those are left alone.)
            let owned = await ownedBlocks(inWindow: windowID, sessionID: sessionID, control: control)
            // Without the view (or before the first welcome), the live model's panes of the
            // window: disowning a block this client does not own changes nothing.
            let ids = owned ?? window(windowID, in: sessionID)?.panes.map(\.id) ?? []
            for id in ids where !blockIDs.contains(id) { blockIDs.append(id) }
        }
        let kept = shown()
        blockIDs.removeAll { kept.contains($0) }
        guard !blockIDs.isEmpty else { return }
        await giveBack(sessionID: sessionID, blockIDs: blockIDs, control: control)
    }

    /// The blocks of `windowID` this client owns, read from `session.view`; nil if the view could
    /// not be read or this client's ID is not known yet.
    private func ownedBlocks(inWindow windowID: String, sessionID: String, control: any ControlTransport) async
        -> [String]?
    {
        guard let me = clientID,
            let view = try? await control.request("session.view", ["session_id": .string(sessionID)]),
            let windows = view["windows"]?.arrayValue
        else { return nil }
        guard let window = windows.first(where: { $0["window_id"]?.stringValue == windowID }) else { return [] }
        var ids: [String] = []
        for layer in window["layers"]?.arrayValue ?? [] {
            for block in layer["blocks"]?.arrayValue ?? [] {
                if let id = block["block_id"]?.stringValue, block["owner"]?.stringValue == me { ids.append(id) }
            }
        }
        return ids
    }

    /// Like `SizePolicy.release`: disowns the blocks, then resizes each that nobody owns now back
    /// to the size recorded before its close. Best-effort: failures are ignored, and a recorded
    /// size may be the phone's (see `closeBlock`) or missing (then the size stays as it is).
    private func giveBack(sessionID: String, blockIDs: [String], control: any ControlTransport) async {
        let sizes = blockIDs.map { closedSizes.removeValue(forKey: $0) }
        guard
            let result = try? await control.request(
                "session.disown_block", ["session_id": .string(sessionID), "block_ids": .array(blockIDs.map { .string($0) })])
        else { return }
        for (blockID, size) in zip(blockIDs, sizes) {
            guard let size else { continue }
            let entry = result["blocks"]?.arrayValue?.first { $0["block_id"]?.stringValue == blockID }
            guard entry?["owner"]?.stringValue == nil else { continue }
            _ = try? await control.blockRequest(
                sessionID: sessionID, blockID: blockID, method: "com.superlogical.terminal.resize",
                args: size.resizeArgs)
        }
    }

    /// Sets a window's label; an empty label restores Rex's default.
    func renameWindow(_ windowID: String, in sessionID: String, to label: String) async {
        do {
            let control = try await control(attachedTo: sessionID)
            _ = try await control.request(
                "session.set_window_label",
                [
                    "session_id": .string(sessionID), "window_id": .string(windowID),
                    "label": .string(label.trimmingCharacters(in: .whitespacesAndNewlines)),
                ])
        } catch {
            onToast?(AppModel.Toast(text: String(localized: "Couldn't rename: \(Self.describe(error))")))
        }
    }

    /// Closes `window` with all its panes and ends their programs, undoably (`client.undo_close`
    /// reopens it). The caller (`AppModel.closeWindow`) has closed an open terminal page on it first.
    func closeWindow(_ window: WindowSummary) async {
        do {
            let control = try await control(attachedTo: window.sessionID)
            _ = try await control.request(
                "session.close_window",
                ["session_id": .string(window.sessionID), "window_id": .string(window.id), "undoable": true])
            onToast?(AppModel.Toast(text: String(localized: "Tab closed"), undoHostID: id))
        } catch {
            onToast?(AppModel.Toast(text: String(localized: "Couldn't close: \(Self.describe(error))")))
        }
    }

    /// Moves `window` one place left (−1) or right (+1) among its session's tabs; nothing past
    /// either end. Rex places a window before another one, or at the end: left goes before the
    /// previous tab, right before the tab after the next one (or to the end).
    func moveWindow(_ window: WindowSummary, by offset: Int) async {
        let windows = windows(in: window.sessionID)
        guard let index = windows.firstIndex(where: { $0.id == window.id }) else { return }
        let target = index + offset
        guard windows.indices.contains(target) else { return }
        let before = offset < 0 ? windows[target].id : windows.indices.contains(target + 1) ? windows[target + 1].id : nil
        await moveWindow(window, before: before)
    }

    /// `session.move_window`: `window` goes just before `before`, or to the end for nil.
    func moveWindow(_ window: WindowSummary, before: String?) async {
        var args: [String: JSONValue] = ["session_id": .string(window.sessionID), "window_id": .string(window.id)]
        if let before { args["before_window_id"] = .string(before) }
        do {
            let control = try await control(attachedTo: window.sessionID)
            _ = try await control.request("session.move_window", .object(args))
        } catch {
            onToast?(AppModel.Toast(text: String(localized: "Couldn't move the tab: \(Self.describe(error))")))
        }
    }

    /// Splits `anchor` (a pane of `window`) in two, a new shell on the right (`.horizontal`) or
    /// below (`.vertical`). The desktop's focus stays (`focus: false`). Returns the new pane once the
    /// lists show it in the window (at most `newBlockWait`), else nil (with a toast when Rex made
    /// it but the lists did not show it in time, or Rex named no block).
    func split(window: WindowSummary, anchor: String, direction: SplitDirection) async -> String? {
        guard splittingIn == nil else { return nil }
        splittingIn = window.id
        defer { splittingIn = nil }
        let blockID: String
        do {
            let control = try await control(attachedTo: window.sessionID)
            let result = try await control.request(
                "session.new_split",
                [
                    "session_id": .string(window.sessionID),
                    "anchor_id": .string(anchor),
                    "direction": .string(direction.rawValue),
                    "side": "after",
                    "layout": Self.shellLayout,
                    "focus": false,
                    "idempotency_key": .string(UUID().uuidString),
                ])
            guard let id = result["block_ids"]?.arrayValue?.first?.stringValue else {
                onToast?(AppModel.Toast(text: String(localized: "The new pane isn't listed yet.")))
                return nil
            }
            blockID = id
        } catch {
            onToast?(AppModel.Toast(text: String(localized: "Couldn't split the pane: \(Self.describe(error))")))
            return nil
        }
        let clock = ContinuousClock()
        let deadline = clock.now + Self.newBlockWait
        while clock.now < deadline {
            if self.window(window.id, in: window.sessionID)?.panes.contains(where: { $0.id == blockID }) == true {
                return blockID
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        onToast?(AppModel.Toast(text: String(localized: "The new pane isn't listed yet.")))
        return nil
    }

    // MARK: session actions

    /// New Session: a session with Rex's own name and one window with a shell. Returns its IDs, or
    /// nil (with a toast) if Rex made none. Creating does not attach this connection to it.
    func newSession() async -> (sessionID: String, windowID: String)? {
        guard !creatingSession else { return nil }
        creatingSession = true
        defer { creatingSession = false }
        do {
            let control = try await availableControl()
            // No labels: Rex names the session (`quiet-meadow`) and the window.
            let result = try await control.request(
                "session.create",
                [
                    "initial_windows": [["layout": Self.shellLayout]],
                    "idempotency_key": .string(UUID().uuidString),
                ])
            guard let sessionID = result["session_id"]?.stringValue,
                let windowID = result["initial_windows"]?.arrayValue?.first?["window_id"]?.stringValue
            else { return nil }
            return (sessionID, windowID)
        } catch {
            onToast?(AppModel.Toast(text: String(localized: "Couldn't create the session: \(Self.describe(error))")))
            return nil
        }
    }

    /// The most a session label can be (`session.set_label`), in Unicode scalars: Rex counts code
    /// points, and a `Character` (an emoji with modifiers, a flag) can be several.
    static let maxSessionLabel = 128

    /// Sets a session's label (trimmed, at most `maxSessionLabel` scalars); an empty one restores
    /// the name Rex chose.
    func renameSession(_ sessionID: String, to label: String) async {
        let scalars = label.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.prefix(Self.maxSessionLabel)
        let trimmed = String(String.UnicodeScalarView(scalars))
        do {
            let control = try await control(attachedTo: sessionID)
            _ = try await control.request(
                "session.set_label",
                ["session_id": .string(sessionID), "label": .string(trimmed)])
        } catch {
            onToast?(AppModel.Toast(text: String(localized: "Couldn't rename: \(Self.describe(error))")))
        }
    }

    /// Ends a session: every program in it stops. Undoable for about a minute (`client.undo_close`
    /// brings it back, as it was). The caller (`AppModel.endSession`) has closed an open terminal
    /// page in it first.
    func destroySession(_ sessionID: String) async {
        do {
            // Undoable only for a client attached to the session.
            let control = try await control(attachedTo: sessionID)
            _ = try await control.request("session.destroy", ["session_id": .string(sessionID), "undoable": true])
            onToast?(AppModel.Toast(text: String(localized: "Session ended"), undoHostID: id))
        } catch {
            onToast?(AppModel.Toast(text: String(localized: "Couldn't end the session: \(Self.describe(error))")))
        }
    }

    // MARK: ports and forwarding

    /// Who asked for the ports followed now (a terminal page's window ID), and the requests to the
    /// live directory, chained so they arrive in order.
    @ObservationIgnored private var portWatchOwner: String?
    @ObservationIgnored private var portWatchTask: Task<Void, Never>?

    /// Follows the listening ports of exactly `blockIDs` (the panes of `owner`, the open window).
    func watchPorts(owner: String, sessionID: String, blockIDs: Set<String>) {
        portWatchOwner = owner
        sendPortWatch(sessionID: sessionID, blockIDs: blockIDs)
    }

    /// `owner` no longer shows its panes: their ports are no longer followed, unless another
    /// page asked for its own meanwhile.
    func stopWatchingPorts(owner: String) {
        guard portWatchOwner == owner else { return }
        portWatchOwner = nil
        sendPortWatch(sessionID: "", blockIDs: [])
    }

    private func sendPortWatch(sessionID: String, blockIDs: Set<String>) {
        let previous = portWatchTask
        let live = self.live
        portWatchTask = Task {
            await previous?.value
            await live.watchPorts(sessionID: sessionID, blockIDs: blockIDs)
        }
    }

    /// The local listeners of `blockIDs` (followed with `watchPorts`), one per port. Empty while
    /// the host is disconnected (the cached list would be stale).
    func forwardablePorts(of blockIDs: [String]) -> [ForwardablePort] {
        guard host.monitored else { return [] }
        return PortInfo.forwardable(blockIDs.compactMap { model.ports(of: $0) })
    }

    /// The forwards to the Mac's ports, by port: a `Tunnel` and its local port, how many browsers
    /// show it, and the watch that stops it once it has been idle for `tunnelIdleStop`.
    @MainActor private final class Forward {
        let tunnel: Tunnel
        let localPort: Int
        /// The browsers showing it (`BrowserTarget.id`).
        var browsers: Set<UUID> = []
        var idleWatch: Task<Void, Never>?

        init(tunnel: Tunnel, localPort: Int) {
            self.tunnel = tunnel
            self.localPort = localPort
        }
    }

    @ObservationIgnored private var tunnels: [Int: Forward] = [:]
    /// Forwards being started, by port: a second ask for the port waits for the same one.
    @ObservationIgnored private var startingTunnels: [Int: StartingForward] = [:]

    /// A forward being started: the attempt's tunnel (so `stopTunnels` can stop it mid-start) and
    /// the task that starts it.
    @MainActor private final class StartingForward {
        var tunnel: Tunnel?
        var task: Task<Forward, any Error>?
    }
    /// The local port each forward last had: a new forward for the port binds it again if it is free,
    /// so a browser left open keeps its URLs across a stop (the grace period ending).
    @ObservationIgnored private var lastLocalPorts: [Int: Int] = [:]
    /// Bumped by `stopTunnels()`: a forward that finishes starting after it is stopped at once.
    @ObservationIgnored private var tunnelGeneration = 0
    /// After the last browser closes, a forward with no connection for this long stops.
    static let tunnelIdleStop: Duration = .seconds(30)

    /// The local port (127.0.0.1) that forwards to `port` on the machine of `sessionID`'s blocks,
    /// starting a forward if there is none running (`targetHost`: what the tunnel dials there).
    func forward(port: Int, targetHost: String, sessionID: String) async throws -> Int {
        guard !isShutDown, host.monitored else { throw HostUnavailable() }
        if let forward = tunnels[port] {
            if await forward.tunnel.state == .running, sessions.contains(where: { $0.id == forward.tunnel.sessionID }) {
                return forward.localPort
            }
            // Stopped, or its session is gone: a new one.
            tunnels[port] = nil
            forward.idleWatch?.cancel()
            await forward.tunnel.stop()
        }
        if let task = startingTunnels[port]?.task { return try await task.value.localPort }
        let directory = self.directory
        let endpoint = self.endpoint
        let preferred = lastLocalPorts[port]
        let generation = tunnelGeneration
        let starting = StartingForward()
        // On the main actor: `starting.tunnel` and the generation are read there by `stopTunnels`.
        let task = Task { @MainActor [weak self] () throws -> Forward in
            @MainActor func make(_ local: Int) throws -> Tunnel {
                // Stopped meanwhile (disconnect, grace period over): no new attempt.
                guard let self, generation == self.tunnelGeneration else { throw CancellationError() }
                let tunnel = Tunnel(
                    sessionID: sessionID, targetPort: port, controls: directory, endpoint: endpoint, localPort: local,
                    targetHost: targetHost)
                starting.tunnel = tunnel
                return tunnel
            }
            if let preferred {
                let tunnel = try make(preferred)
                if let local = try? await tunnel.start() { return Forward(tunnel: tunnel, localPort: local) }
                await tunnel.stop()
            }
            let tunnel = try make(0)
            return Forward(tunnel: tunnel, localPort: try await tunnel.start())
        }
        starting.task = task
        startingTunnels[port] = starting
        defer { if startingTunnels[port] === starting { startingTunnels[port] = nil } }
        let forward: Forward
        do {
            forward = try await task.value
        } catch {
            TrikeLog.log("forward", "\(logTag) forward to port \(port) failed: \(TrikeLog.describe(error))")
            throw error
        }
        guard !isShutDown, host.monitored, generation == tunnelGeneration else {
            await forward.tunnel.stop()
            throw generation == tunnelGeneration ? HostUnavailable() : CancellationError()
        }
        tunnels[port] = forward
        lastLocalPorts[port] = forward.localPort
        // Nobody may open it after all: it stops when idle like any other.
        if forward.browsers.isEmpty { watchIdle(port, forward) }
        return forward.localPort
    }

    /// The local port of a running forward to `port`; nil if there is none.
    func forwardedPort(_ port: Int) -> Int? { tunnels[port]?.localPort }

    /// The browser `id` shows the forward to `port` (idempotent; call it again after every
    /// `forward`, which may have started a new one). `browserClosed` when it goes.
    func browserOpened(port: Int, id: UUID) {
        guard let forward = tunnels[port] else { return }
        forward.browsers.insert(id)
        forward.idleWatch?.cancel()
        forward.idleWatch = nil
    }

    /// The browser `id` on `port` closed: once no browser shows it and it has had no connection
    /// for `tunnelIdleStop`, the forward stops (and its block is closed).
    func browserClosed(port: Int, id: UUID) {
        guard let forward = tunnels[port], forward.browsers.remove(id) != nil else { return }
        if forward.browsers.isEmpty { watchIdle(port, forward) }
    }

    private func watchIdle(_ port: Int, _ forward: Forward) {
        forward.idleWatch?.cancel()
        forward.idleWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled, let self, self.tunnels[port] === forward, forward.browsers.isEmpty else { return }
                let state = await forward.tunnel.state
                let idle = await forward.tunnel.idleDuration()
                guard state == .running else {
                    self.tunnels[port] = nil
                    return
                }
                if let idle, idle >= Self.tunnelIdleStop {
                    self.tunnels[port] = nil
                    TrikeLog.log("forward", "\(self.logTag) forward to port \(port) idle: stopping")
                    await forward.tunnel.stop()
                    return
                }
            }
        }
    }

    /// Stops every forward (their blocks are closed while the connection is still up).
    func stopTunnels() async {
        tunnelGeneration += 1
        let all = Array(tunnels.values)
        tunnels = [:]
        for forward in all { forward.idleWatch?.cancel() }
        // Forwards still starting stop too (a start in flight throws; its block, if made, is closed).
        let starting = startingTunnels.values.compactMap(\.tunnel)
        startingTunnels = [:]
        let stopping = all.map(\.tunnel) + starting
        await withTaskGroup(of: Void.self) { group in
            for tunnel in stopping { group.addTask { await tunnel.stop() } }
        }
    }

    // MARK: terminal

    /// The panes of a window on this host's control connection, their streams through the same
    /// endpoint. Each pane's `BlockSession` draws into a new `GhosttyBridge` from `bridges` (a
    /// bridge serves one session: its streams have one consumer). Nothing opens until the page
    /// applies a layout and mode.
    func openWindowSession(sessionID: String, windowID: String, bridges: PaneBridges) -> WindowSession {
        WindowSession(
            sessionID: sessionID, windowID: windowID, controls: directory, data: LiveDataConnector(resolve: endpoint),
            makeRenderer: { [weak bridges] blockID in bridges?.make(blockID) ?? GhosttyBridge() })
    }
}
