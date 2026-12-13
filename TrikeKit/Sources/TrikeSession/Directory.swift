import Foundation
import TrikeClient
import TrikeProtocol

public struct SessionSummary: Sendable, Identifiable, Hashable {
    public let id: String
    public let label: String
    /// Terminal blocks in the session (placed or detached).
    public let terminalCount: Int
    public let counts: StatusCounts

    public init(id: String, label: String, terminalCount: Int, counts: StatusCounts = StatusCounts()) {
        self.id = id
        self.label = label
        self.terminalCount = terminalCount
        self.counts = counts
    }
}

public enum BlockOwner: Sendable, Hashable {
    /// No client owns the block.
    case none
    /// This app's control connection owns it.
    case thisDevice
    /// Another client owns it (normally Rex.app on the Mac).
    case other
}

public struct BlockSummary: Sendable, Identifiable, Hashable {
    public let id: String
    public let sessionID: String
    /// The block's own label: for terminals the flavor name (`shell`).
    public let label: String
    public let owner: BlockOwner
    /// The label of the window the block sits in (where Rex keeps the user's names); nil if the
    /// block is in no window or the view could not be read.
    public let windowLabel: String?
    /// The terminal's title (`com.superlogical.terminal.title`); nil if it could not be read.
    public let title: String?
    public let status: BlockStatus?
    public let windowID: String?
    /// What runs in the terminal (`ProgramIdentity.identify`).
    public let program: ProgramIdentity?
    /// The working directory (`terminal.pwd`): the path of its `file://host/path` URL, host dropped.
    public let pwd: String?

    public init(
        id: String, sessionID: String, label: String, owner: BlockOwner, windowLabel: String? = nil,
        title: String? = nil, status: BlockStatus? = nil, windowID: String? = nil, program: ProgramIdentity? = nil,
        pwd: String? = nil
    ) {
        self.status = status
        self.windowID = windowID
        self.program = program
        self.pwd = pwd
        self.id = id
        self.sessionID = sessionID
        self.label = label
        self.owner = owner
        self.windowLabel = windowLabel
        self.title = title
    }

    /// The same block with `status` in place of its own (everything else copied).
    public func withStatus(_ status: BlockStatus?) -> BlockSummary {
        BlockSummary(
            id: id, sessionID: sessionID, label: label, owner: owner, windowLabel: windowLabel, title: title,
            status: status, windowID: windowID, program: program, pwd: pwd)
    }

    /// What to call the block: the window's label unless it is Rex's default (`Window 1a2b3c4d`),
    /// else the terminal title, else the block label (else the ID). Blank names don't count.
    public var displayName: String {
        if let window = Self.trimmed(windowLabel), !Self.isDefaultWindowLabel(window) { return window }
        if let title = Self.trimmed(title) { return title }
        return Self.trimmed(label) ?? id
    }

    /// The status text while a program reports one, else the terminal title when it adds something
    /// to `displayName`.
    public var subtitle: String? {
        if let text = Self.trimmed(status?.text) { return text }
        guard let title = Self.trimmed(title), title != displayName else { return nil }
        return title
    }

    /// Rex names an unnamed window `Window <8 lowercase hex digits>`.
    public static func isDefaultWindowLabel(_ label: String) -> Bool {
        let prefix = "Window "
        guard label.hasPrefix(prefix) else { return false }
        let digits = label.utf8.dropFirst(prefix.utf8.count)
        return digits.count == 8 && digits.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }

    static func trimmed(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }
}

/// One Rex window (a tab on the desktop) and its terminal panes.
public struct WindowSummary: Sendable, Identifiable, Hashable {
    public let id: String  // window_id
    public let sessionID: String
    public let label: String?  // nil if Rex's default label
    public let layout: WindowLayout
    /// Rex's (the desktop's) focus: only for the row icon and name, never moved by the phone.
    public let focusedBlockID: String?
    public let panes: [BlockSummary]  // tiled, then floating

    public init(
        id: String, sessionID: String, label: String?, layout: WindowLayout, focusedBlockID: String?,
        panes: [BlockSummary]
    ) {
        self.id = id
        self.sessionID = sessionID
        self.label = label
        self.layout = layout
        self.focusedBlockID = focusedBlockID
        self.panes = panes
    }

    /// The pane Rex has focused, else the first.
    public var focusedPane: BlockSummary? {
        panes.first { $0.id == focusedBlockID } ?? panes.first
    }

    /// The window's label unless it is Rex's default; else the focused pane's title unless it is
    /// just a prompt's `user@host:path`; else the last component of its working directory; else
    /// its program's name; else nil (the app shows its localized "Window").
    public var displayName: String? {
        if let label = BlockSummary.trimmed(label), !BlockSummary.isDefaultWindowLabel(label) { return label }
        let pane = focusedPane
        if let title = BlockSummary.trimmed(pane?.title), !Self.isPromptTitle(title) { return title }
        if let pwd = BlockSummary.trimmed(pane?.pwd) {
            let last = (pwd as NSString).lastPathComponent
            return last.isEmpty ? pwd : last
        }
        return BlockSummary.trimmed(pane?.program?.name)
    }

    /// The most urgent pane status (`blocked` > `error` > `working` > `done`); among equals the
    /// first pane's.
    public var status: BlockStatus? {
        var best: BlockStatus?
        for pane in panes {
            guard let status = pane.status else { continue }
            if best == nil || status.state > best!.state { best = status }
        }
        return best
    }

    /// A shell's default title: `user@host:path` (and nothing more telling).
    static func isPromptTitle(_ title: String) -> Bool {
        guard let colon = title.firstIndex(of: ":") else { return false }
        let head = title[..<colon]
        guard let at = head.firstIndex(of: "@"), at != head.startIndex, head.index(after: at) != head.endIndex
        else { return false }
        return !head.contains(where: \.isWhitespace)
    }
}

/// The app's single control connection, shared by `LiveDirectory` (the lists) and `BlockSession`.
///
/// The connection is opened on first use and bootstrapped with no session attached
/// (`event_scope: "all"`, `attach_session_ids: []`), which lets it list every session and delivers
/// every session's events, `block_event`s included (`LiveDirectory` consumes them).
/// `BlockSession` attaches the one session it opens.
///
/// A connection that died silently (network switch, no RST) is marked closed by the client
/// keepalive within about 10 s, and the next `connection()` opens a new one. As a fallback, a
/// request that times out (`RequestTimedOut`) is also taken as a dead connection: it is closed and
/// dropped.
///
/// After such a drop the next connect passes the last welcome's reconnect token to the connector,
/// asking the server to continue the same client: a `resumed` connection keeps its client ID (and
/// the blocks it owns). An intentional `disconnect()` forgets the token, so the next connect is a
/// new client.
public actor Directory: ControlConnecting {
    /// Opens a control connection; `reconnectToken` (a secret, never log it) is the last welcome's
    /// token after a drop, nil for a fresh client.
    public typealias Connector = @Sendable (_ reconnectToken: String?) async throws -> any ControlTransport

    public static let terminalCreator = "com.superlogical.terminal"

    private let connector: Connector
    private var current: SharedControl?
    private var pending: Task<(SharedControl, String?), Error>?
    /// Bumped by `disconnect()`; a connect that finishes after it is thrown away.
    private var generation = 0
    /// This connection's client ID (from `session.bootstrap`), to recognise blocks we own.
    public private(set) var clientID: String?
    /// The last welcome's token; never logged.
    private var reconnectToken: String?
    /// Prefixes this directory's log lines (the app's host tag); may be empty.
    private let logTag: String

    /// `logTag` prefixes the lines this directory writes to `TrikeLog` (category `control`).
    public init(connector: @escaping Connector, logTag: String = "") {
        self.connector = connector
        self.logTag = logTag
    }

    private func trace(_ message: String) {
        TrikeLog.log("control", logTag.isEmpty ? message : "\(logTag) \(message)")
    }

    public func connection() async throws -> ControlConnection {
        if let current, !(await current.isClosed) { return ControlConnection(transport: current, clientID: clientID) }
        let generation = self.generation
        if let pending {
            let result = try await pending.value
            // A `disconnect()` meanwhile: the call that started this connect closes the connection
            // and throws; don't hand it out either.
            guard generation == self.generation else { throw CancellationError() }
            return ControlConnection(transport: result.0, clientID: result.1)
        }
        let connector = self.connector
        let token = reconnectToken
        let onTimeout: @Sendable (SharedControl) async -> Void = { [weak self] dead in
            await self?.drop(dead)
        }
        let task = Task { () async throws -> (SharedControl, String?) in
            let control = try await connector(token)
            // The welcome used up the token we sent: keep its new one now, so a failed bootstrap
            // does not leave us with neither.
            self.keepToken(control.reconnectToken, ifGeneration: generation)
            do {
                let boot = try await control.request(
                    "session.bootstrap", ["event_scope": "all", "attach_session_ids": []])
                return (SharedControl(control, onTimeout: onTimeout), boot["client_id"]?.stringValue)
            } catch {
                await control.close()
                throw error
            }
        }
        pending = task
        let result: (SharedControl, String?)
        do {
            result = try await task.value
        } catch {
            if generation == self.generation { pending = nil }
            throw error
        }
        guard generation == self.generation else {
            await result.0.close()
            throw CancellationError()
        }
        pending = nil
        current = result.0
        clientID = result.1
        reconnectToken = result.0.reconnectToken ?? reconnectToken
        return ControlConnection(transport: result.0, clientID: result.1)
    }

    /// A welcome's token, unless a `disconnect()` since the connect began forgot the token on purpose.
    private func keepToken(_ token: String?, ifGeneration generation: Int) {
        guard generation == self.generation, let token else { return }
        reconnectToken = token
    }

    public func existingControl() async -> (any ControlTransport)? {
        guard let current, !(await current.isClosed) else { return nil }
        return current
    }

    /// An intentional leave (grace period over, server changed): the token is forgotten, so the
    /// next connect starts a new client.
    public func disconnect() async {
        if current != nil || pending != nil { trace("leaving: the next connect is a new client") }
        reconnectToken = nil
        await dropCurrent()
    }

    /// A connection that broke: the token is kept, so the next connect tries to continue the client.
    /// If it is already closed, it is only forgotten: a connect already under way (a token
    /// reconnect another caller waits for) goes on.
    public func disconnect(ifCurrent control: any ControlTransport) async {
        guard let current, current === control else {
            await control.close()  // an older connection: closing it cannot hurt the current one
            return
        }
        if await current.isClosed {
            if self.current === current {
                self.current = nil
                clientID = nil
            }
            return
        }
        trace("replacing the connection, keeping the token")
        await dropCurrent()
    }

    /// Closes and forgets the current connection (and any connect in flight); keeps the token.
    private func dropCurrent() async {
        generation += 1
        pending?.cancel()
        pending = nil
        let old = current
        current = nil
        clientID = nil
        await old?.close()
    }

    /// A request on `dead` timed out: forget it if it is still the current connection.
    private func drop(_ dead: SharedControl) {
        guard current === dead else { return }
        trace("a request timed out: dropping the connection")
        current = nil
        clientID = nil
    }
}

/// The connection `Directory` hands out: forwards to the real one, and on `RequestTimedOut` closes
/// it and has the directory drop it, so the request's caller and every later user see it closed.
final class SharedControl: ControlTransport {
    /// The connection itself; detail fetches go to it directly (see `LiveDirectory.fetchDetails`).
    let base: any ControlTransport
    private let onTimeout: @Sendable (SharedControl) async -> Void

    init(_ base: any ControlTransport, onTimeout: @escaping @Sendable (SharedControl) async -> Void) {
        self.base = base
        self.onTimeout = onTimeout
    }

    func request(_ method: String, _ payload: JSONValue) async throws -> JSONValue {
        do {
            return try await base.request(method, payload)
        } catch let error as RequestTimedOut {
            await onTimeout(self)
            await base.close()
            throw error
        }
    }

    func requestWithSeq(_ method: String, _ payload: JSONValue) async throws -> (payload: JSONValue, seq: Int) {
        do {
            return try await base.requestWithSeq(method, payload)
        } catch let error as RequestTimedOut {
            await onTimeout(self)
            await base.close()
            throw error
        }
    }

    var eventStream: AsyncStream<JSONValue>? { base.eventStream }

    var reconnectToken: String? { base.reconnectToken }

    var lastRoundTrip: Duration? {
        get async { await base.lastRoundTrip }
    }

    func measureRoundTrip() async -> Duration? { await base.measureRoundTrip() }

    var isClosed: Bool {
        get async { await base.isClosed }
    }

    func close() async {
        await base.close()
    }
}

