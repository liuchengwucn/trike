import Foundation
import TrikeClient
import TrikeProtocol

/// Rex's sessions, their windows (layout trees) and terminal blocks (in Rex's window order) and
/// each block's title, program status, foreground process and working directory, built from
/// snapshots and kept current by control events. A pure value: the
/// caller (`LiveDirectory`) does the requests and feeds the results and events in.
///
/// Snapshot + events (the protocol's rule): while a fetch for a key is in flight, events for that
/// key are held; when its result arrives (with the response's `seq`), the result is applied and then
/// only the held events with a higher `seq`. Structural changes (windows, blocks) are not modelled
/// event by event: they ask for the session's layout to be fetched again (`Effect.refetchLayout`).
/// Process and pwd changes are fetched again too (`Effect.fetchProcess` / `fetchPwd`): their event
/// payloads are partial.
public struct DirectoryModel: Sendable {
    public enum Key: Hashable, Sendable {
        case sessions
        case layout(String)  // session ID: session.list_blocks + session.view
        case title(String)  // block ID
        case status(String)  // block ID
        case process(String)  // block ID: com.superlogical.terminal.process
        case pwd(String)  // block ID: com.superlogical.terminal.pwd
        case ports(String)  // block ID: com.superlogical.terminal.ports (watched blocks only)
    }

    public enum Effect: Hashable, Sendable {
        case refetchLayout(String)
        case fetchDetails(sessionID: String, blockIDs: [String])
        case fetchProcess(sessionID: String, blockID: String)
        case fetchPwd(sessionID: String, blockID: String)
        case resync
    }

    struct Session: Sendable {
        var id: String
        var label: String
        var revision = -1
        var blockIDs: [String] = []
        /// In Rex's window order, from the last applied `session.view`.
        var windows: [WindowEntry] = []
    }

    struct WindowEntry: Sendable, Hashable {
        var id: String
        var label: String?
        var focusedBlockID: String?
        var layout: WindowLayout
    }

    struct Block: Sendable {
        var id: String
        var sessionID: String
        var label: String
        var windowID: String?
        var windowLabel: String?
        var owner: String?
        var title: String?
        var statuses: [String: ProgramStatus] = [:]
        /// The `foreground` object of `terminal.process`.
        var process: JSONValue?
        /// The path of `terminal.pwd`'s `file://host/path`, percent-decoded, host dropped.
        var pwd: String?

        /// The root status record's `effective_app ?? app`; without one, the first other record's
        /// (by ID) that has an app. Idle records don't count (the program may have exited).
        var statusApp: String? {
            if let root = statuses[""], root.state != .idle, let app = root.app { return app }
            return statuses.sorted { $0.key < $1.key }.lazy.filter { $0.value.state != .idle }.compactMap(\.value.app)
                .first
        }
    }

    struct Held: Sendable {
        var seq: Int
        var payload: JSONValue
    }

    public private(set) var sessionOrder: [String] = []
    /// A `session.list` result has been applied at least once.
    public private(set) var hasLoaded = false
    private var sessionsByID: [String: Session] = [:]
    private var blocksByID: [String: Block] = [:]
    private var held: [Key: [Held]] = [:]
    /// In-flight fetches per key; events for a key are held while this is above zero.
    private var holdCount: [Key: Int] = [:]
    /// The seq of the newest result applied per key; an older result arriving later is stale.
    private var lastApplied: [Key: Int] = [:]
    /// Blocks whose title and status must be fetched again (a full sync is under way).
    private var needsDetails: Set<String> = []
    private var lastSeq = 0
    /// The blocks whose listening ports are followed (the open window's panes), and their ports as
    /// last reported (absent until the first `terminal.ports` result or `ports_changed` event).
    public private(set) var portWatch: Set<String> = []
    private var portsByBlock: [String: [PortInfo]] = [:]

    public init() {}

    // MARK: connection

    /// A new control connection: its events start again at seq 1 and nothing is in flight. The data
    /// stays (shown until the full sync replaces it).
    public mutating func resetConnection() {
        lastSeq = 0
        held = [:]
        holdCount = [:]
        lastApplied = [:]
        for id in sessionsByID.keys { sessionsByID[id]?.revision = -1 }
    }

    /// A full sync starts: every known block gets its title and status fetched again with its layout.
    public mutating func beginFullSync() {
        needsDetails.formUnion(blocksByID.keys)
    }

    // MARK: fetches

    public mutating func beginFetch(_ key: Key) {
        holdCount[key, default: 0] += 1
        if held[key] == nil { held[key] = [] }
    }

    /// The fetch failed: apply what was held for it.
    public mutating func abandonFetch(_ key: Key) -> [Effect] {
        finish(key, seq: 0, applied: true)
    }

    public mutating func finishSessions(_ list: JSONValue, seq: Int) -> [Effect] {
        if isStale(.sessions, seq) { return finish(.sessions, seq: lastApplied[.sessions] ?? seq, applied: true) }
        var effects: [Effect] = []
        var order: [String] = []
        for entry in list["sessions"]?.arrayValue ?? [] {
            guard let id = entry["session_id"]?.stringValue else { continue }
            let label = entry["label"]?.stringValue ?? ""
            order.append(id)
            if sessionsByID[id] == nil {
                sessionsByID[id] = Session(id: id, label: label)
                effects.append(.refetchLayout(id))
            } else {
                sessionsByID[id]?.label = label
            }
        }
        for gone in Set(sessionOrder).subtracting(order) { removeSession(gone) }
        sessionOrder = order
        hasLoaded = true
        lastApplied[.sessions] = seq
        return effects + finish(.sessions, seq: seq, applied: true)
    }

    /// One session's layout: `blocks` is the `session.list_blocks` result (owners, blocks in no
    /// window), `view` the `session.view` result (windows in order). Terminal blocks only. A view
    /// older than the one applied last is ignored.
    public mutating func finishLayout(sessionID: String, view: JSONValue, blocks: JSONValue, seq: Int) -> [Effect] {
        if isStale(.layout(sessionID), seq) { return finish(.layout(sessionID), seq: lastApplied[.layout(sessionID)] ?? seq, applied: true) }
        guard var session = sessionsByID[sessionID] else {
            return finish(.layout(sessionID), seq: seq, applied: true)
        }
        let revision = view["revision"]?.intValue ?? session.revision
        guard revision >= session.revision else {
            return finish(.layout(sessionID), seq: seq, applied: true)
        }
        lastApplied[.layout(sessionID)] = seq

        var listed: [String: JSONValue] = [:]
        for block in blocks["blocks"]?.arrayValue ?? []
        where block["creator_name"]?.stringValue == Directory.terminalCreator {
            if let id = block["block_id"]?.stringValue { listed[id] = block }
        }
        var order: [(id: String, windowID: String?, windowLabel: String?)] = []
        var placed = Set<String>()
        var windows: [WindowEntry] = []
        for window in view["windows"]?.arrayValue ?? [] {
            let windowID = window["window_id"]?.stringValue
            let windowLabel = window["label"]?.stringValue
            if let windowID {
                windows.append(
                    WindowEntry(
                        id: windowID, label: windowLabel, focusedBlockID: window["focused_block_id"]?.stringValue,
                        layout: WindowLayout.parse(window: window)))
            }
            for block in TrikeClient.blocks(inView: ["windows": [window]]) {
                guard let id = block["block_id"]?.stringValue, listed[id] != nil, placed.insert(id).inserted
                else { continue }
                order.append((id, windowID, windowLabel))
            }
        }
        for id in listed.keys.sorted() where !placed.contains(id) { order.append((id, nil, nil)) }

        var fresh = Set<String>()
        for entry in order {
            let source = listed[entry.id]!
            var block =
                blocksByID[entry.id]
                ?? {
                    fresh.insert(entry.id)
                    return Block(id: entry.id, sessionID: sessionID, label: "")
                }()
            block.label = source["label"]?.stringValue ?? ""
            block.owner = source["owner"]?.stringValue
            block.windowID = entry.windowID
            block.windowLabel = entry.windowLabel
            blocksByID[entry.id] = block
        }
        let kept = Set(order.map(\.id))
        for id in session.blockIDs where !kept.contains(id) {
            blocksByID[id] = nil
            needsDetails.remove(id)
        }
        session.blockIDs = order.map(\.id)
        session.windows = windows
        session.revision = revision
        sessionsByID[sessionID] = session
        let details = order.map(\.id).filter { fresh.contains($0) || needsDetails.contains($0) }
        needsDetails.subtract(details)
        var effects: [Effect] = details.isEmpty ? [] : [.fetchDetails(sessionID: sessionID, blockIDs: details)]
        effects += finish(.layout(sessionID), seq: seq, applied: true)
        return effects
    }

    public mutating func finishTitle(blockID: String, title: String?, seq: Int) -> [Effect] {
        if isStale(.title(blockID), seq) { return finish(.title(blockID), seq: lastApplied[.title(blockID)] ?? seq, applied: true) }
        lastApplied[.title(blockID)] = seq
        blocksByID[blockID]?.title = title
        return finish(.title(blockID), seq: seq, applied: true)
    }

    public mutating func finishStatus(blockID: String, records: JSONValue, seq: Int) -> [Effect] {
        if isStale(.status(blockID), seq) { return finish(.status(blockID), seq: lastApplied[.status(blockID)] ?? seq, applied: true) }
        lastApplied[.status(blockID)] = seq
        if blocksByID[blockID] != nil {
            var statuses: [String: ProgramStatus] = [:]
            for record in records["records"]?.arrayValue ?? [] {
                statuses[record["id"]?.stringValue ?? ""] = ProgramStatus(record: record)
            }
            blocksByID[blockID]?.statuses = statuses
        }
        return finish(.status(blockID), seq: seq, applied: true)
    }

    /// A `terminal.process` result: keeps its `foreground` object.
    public mutating func finishProcess(blockID: String, result: JSONValue, seq: Int) -> [Effect] {
        if isStale(.process(blockID), seq) {
            return finish(.process(blockID), seq: lastApplied[.process(blockID)] ?? seq, applied: true)
        }
        lastApplied[.process(blockID)] = seq
        let foreground = result["foreground"]
        blocksByID[blockID]?.process = foreground == .null ? nil : foreground
        return finish(.process(blockID), seq: seq, applied: true)
    }

    /// A `terminal.pwd` result (`{pwd: "file://host/path", owner}`).
    public mutating func finishPwd(blockID: String, result: JSONValue, seq: Int) -> [Effect] {
        if isStale(.pwd(blockID), seq) {
            return finish(.pwd(blockID), seq: lastApplied[.pwd(blockID)] ?? seq, applied: true)
        }
        lastApplied[.pwd(blockID)] = seq
        blocksByID[blockID]?.pwd = Self.path(fromPwd: result["pwd"]?.stringValue)
        return finish(.pwd(blockID), seq: seq, applied: true)
    }

    /// A `terminal.ports` result for a watched block (the whole list).
    public mutating func finishPorts(blockID: String, result: JSONValue, seq: Int) -> [Effect] {
        if isStale(.ports(blockID), seq) {
            return finish(.ports(blockID), seq: lastApplied[.ports(blockID)] ?? seq, applied: true)
        }
        lastApplied[.ports(blockID)] = seq
        if portWatch.contains(blockID) { portsByBlock[blockID] = PortInfo.parse(result) }
        return finish(.ports(blockID), seq: seq, applied: true)
    }

    /// Follows the listening ports of exactly `blockIDs` (the open window's panes; empty: none).
    /// Returns the blocks newly followed, whose ports the caller fetches. Ports of blocks no longer
    /// followed are dropped.
    public mutating func watchPorts(_ blockIDs: Set<String>) -> Set<String> {
        let added = blockIDs.subtracting(portWatch)
        for gone in portWatch.subtracting(blockIDs) {
            portsByBlock[gone] = nil
            lastApplied[.ports(gone)] = nil
        }
        portWatch = blockIDs
        return added
    }

    /// The ports a followed block listens on (all addresses; `PortInfo.forwardable` picks the
    /// local ones); nil while not known.
    public func ports(of blockID: String) -> [PortInfo]? { portsByBlock[blockID] }

    /// The path of an OSC 7 URL (`file://host/path`), percent-decoded, host dropped; a bare path is
    /// taken as is. Nil when there is no path.
    static func path(fromPwd url: String?) -> String? {
        guard let url, !url.isEmpty else { return nil }
        var path = Substring(url)
        if url.lowercased().hasPrefix("file://") {
            let rest = url.dropFirst("file://".count)
            guard let slash = rest.firstIndex(of: "/") else { return nil }
            path = rest[slash...]
        }
        let decoded = String(path).removingPercentEncoding ?? String(path)
        return decoded.isEmpty ? nil : decoded
    }

    public mutating func removeSession(_ id: String) {
        for block in sessionsByID[id]?.blockIDs ?? [] {
            blocksByID[block] = nil
            needsDetails.remove(block)
            portsByBlock[block] = nil
        }
        sessionsByID[id] = nil
        sessionOrder.removeAll { $0 == id }
    }

    private func isStale(_ key: Key, _ seq: Int) -> Bool {
        if let last = lastApplied[key] { return seq < last }
        return false
    }

    /// One fetch for `key` is over. Held events are dropped once no fetch is in flight; a stale
    /// result (`applied == false`) only releases its hold. Otherwise the events newer than the result
    /// are applied now (and stay held while other fetches of the key are still running).
    private mutating func finish(_ key: Key, seq: Int, applied: Bool) -> [Effect] {
        let count = max((holdCount[key] ?? 1) - 1, 0)
        holdCount[key] = count > 0 ? count : nil
        let events = held[key] ?? []
        held[key] = count > 0 ? (applied ? events.filter { $0.seq > seq } : events) : nil
        guard applied else { return [] }
        var effects: [Effect] = []
        for event in events where event.seq > seq { effects += perform(event.payload) }
        return effects
    }

    // MARK: events

    /// One control event message (`{"type":"event","seq":…,"payload":…}`).
    public mutating func apply(event message: JSONValue) -> [Effect] {
        guard let seq = message["seq"]?.intValue, let payload = message["payload"] else { return [] }
        var effects: [Effect] = []
        if seq != lastSeq + 1 { effects.append(.resync) }  // a gap: events were lost
        lastSeq = seq
        if let key = Self.key(for: payload), (holdCount[key] ?? 0) > 0 {
            held[key]!.append(Held(seq: seq, payload: payload))
            return effects
        }
        return effects + perform(payload)
    }

    /// The fetch an event's change would be overwritten by; nil for events that only cause a
    /// refetch (holding those back gains nothing).
    static func key(for payload: JSONValue) -> Key? {
        switch payload["type"]?.stringValue {
        case "session_created", "session_destroyed", "session_moved": return .sessions
        case "session_event":
            let event = payload["payload"]?["event"]
            let sessionID = payload["payload"]?["session_id"]?.stringValue ?? ""
            switch event?["type"]?.stringValue {
            case "session_label_changed": return .sessions
            case "block_owner_changed", "session_view_changed", "window_created", "window_closed",
                "window_label_changed", "block_created", "block_closed":
                return .layout(sessionID)
            case "block_event":
                let inner = event?["payload"]
                guard let blockID = inner?["block_id"]?.stringValue else { return nil }
                switch inner?["name"]?.stringValue {
                case "title_changed": return .title(blockID)
                case "program_status_changed", "program_status_removed": return .status(blockID)
                case "process_changed": return .process(blockID)
                case "pwd_changed": return .pwd(blockID)
                case "ports_changed": return .ports(blockID)
                default: return nil
                }
            default: return nil
            }
        default: return nil
        }
    }

    private mutating func perform(_ payload: JSONValue) -> [Effect] {
        let body = payload["payload"]
        switch payload["type"]?.stringValue {
        case "event_dropped":
            return [.resync]
        case "session_created":
            guard let id = body?["session"]?["session_id"]?.stringValue else { return [] }
            if sessionsByID[id] == nil {
                sessionsByID[id] = Session(id: id, label: body?["session"]?["label"]?.stringValue ?? "")
                sessionOrder.append(id)
            }
            return [.refetchLayout(id)]
        case "session_destroyed":
            if let id = body?["session_id"]?.stringValue { removeSession(id) }
            return []
        case "session_moved":
            guard let id = body?["session_id"]?.stringValue, sessionOrder.contains(id) else { return [] }
            sessionOrder.removeAll { $0 == id }
            if let before = body?["before_session_id"]?.stringValue, let index = sessionOrder.firstIndex(of: before) {
                sessionOrder.insert(id, at: index)
            } else {
                sessionOrder.append(id)
            }
            return []
        case "session_event":
            guard let sessionID = body?["session_id"]?.stringValue, sessionsByID[sessionID] != nil,
                let event = body?["event"]
            else { return [] }
            return performSessionEvent(sessionID, event)
        default:
            return []
        }
    }

    private mutating func performSessionEvent(_ sessionID: String, _ event: JSONValue) -> [Effect] {
        let body = event["payload"]
        switch event["type"]?.stringValue {
        case "session_label_changed":
            if let label = body?["label"]?.stringValue { sessionsByID[sessionID]?.label = label }
            return []
        case "session_view_changed":
            let revision = body?["revision"]?.intValue ?? Int.max
            return revision > (sessionsByID[sessionID]?.revision ?? -1) ? [.refetchLayout(sessionID)] : []
        case "window_created", "window_closed", "window_label_changed", "block_created":
            return [.refetchLayout(sessionID)]
        case "block_closed":
            if let id = body?["block_id"]?.stringValue {
                blocksByID[id] = nil
                sessionsByID[sessionID]?.blockIDs.removeAll { $0 == id }
            }
            return [.refetchLayout(sessionID)]
        case "block_owner_changed":
            if let id = body?["block_id"]?.stringValue, blocksByID[id] != nil {
                blocksByID[id]?.owner = body?["owner"]?.stringValue
            }
            return []
        case "block_event":
            guard let id = body?["block_id"]?.stringValue, blocksByID[id] != nil else { return [] }
            let fields = body?["payload"]
            switch body?["name"]?.stringValue {
            case "title_changed":
                blocksByID[id]?.title = fields?["title"]?.stringValue
            case "program_status_changed":
                if let record = fields?["record"] {
                    blocksByID[id]?.statuses[fields?["id"]?.stringValue ?? ""] = ProgramStatus(record: record)
                }
            case "program_status_removed":
                for removed in fields?["ids"]?.arrayValue ?? [] {
                    if let key = removed.stringValue { blocksByID[id]?.statuses[key] = nil }
                }
            case "process_changed":
                return [.fetchProcess(sessionID: sessionID, blockID: id)]
            case "pwd_changed":
                return [.fetchPwd(sessionID: sessionID, blockID: id)]
            case "ports_changed":
                // The payload is the whole list, as `terminal.ports` returns it.
                if portWatch.contains(id), let fields { portsByBlock[id] = PortInfo.parse(fields) }
            default:
                break
            }
            return []
        default:
            return []
        }
    }

    // MARK: output

    public func sessions() -> [SessionSummary] {
        sessionOrder.compactMap { id in
            guard let session = sessionsByID[id] else { return nil }
            var counts = StatusCounts()
            for blockID in session.blockIDs {
                switch blocksByID[blockID].flatMap({ BlockStatus.summarize($0.statuses) })?.state {
                case .blocked: counts.blocked += 1
                case .working: counts.working += 1
                case .error: counts.error += 1
                default: break
                }
            }
            return SessionSummary(id: id, label: session.label, terminalCount: session.blockIDs.count, counts: counts)
        }
    }

    public func blocks(sessionID: String, me: String?) -> [BlockSummary] {
        (sessionsByID[sessionID]?.blockIDs ?? []).compactMap { block(id: $0, me: me) }
    }

    public func block(id: String, me: String?) -> BlockSummary? {
        guard let block = blocksByID[id] else { return nil }
        let owner: BlockOwner =
            switch block.owner {
            case nil: .none
            case let value? where value == me: .thisDevice
            default: .other
            }
        return BlockSummary(
            id: block.id, sessionID: block.sessionID, label: block.label, owner: owner,
            windowLabel: block.windowLabel, title: block.title, status: BlockStatus.summarize(block.statuses),
            windowID: block.windowID,
            program: ProgramIdentity.identify(statusApp: block.statusApp, process: block.process, title: block.title),
            pwd: block.pwd)
    }

    /// The session's windows in Rex's order, each with its terminal panes (tiled in reading order,
    /// then floating). Windows without a terminal pane are left out.
    public func windows(sessionID: String, me: String?) -> [WindowSummary] {
        (sessionsByID[sessionID]?.windows ?? []).compactMap { summary(of: $0, sessionID: sessionID, me: me) }
    }

    public func window(sessionID: String, id: String, me: String?) -> WindowSummary? {
        guard let entry = sessionsByID[sessionID]?.windows.first(where: { $0.id == id }) else { return nil }
        return summary(of: entry, sessionID: sessionID, me: me)
    }

    /// The window with its layout restricted to its terminal panes (other blocks pruned), so the
    /// layout's panes are exactly `panes`.
    private func summary(of entry: WindowEntry, sessionID: String, me: String?) -> WindowSummary? {
        let terminals = Set(
            (entry.layout.tiledBlockIDs + entry.layout.floatingBlockIDs).filter { blocksByID[$0]?.sessionID == sessionID })
        let layout = entry.layout.restricted(to: terminals)
        let panes = (layout.tiledBlockIDs + layout.floatingBlockIDs).compactMap { block(id: $0, me: me) }
        guard !panes.isEmpty else { return nil }
        let label = entry.label.flatMap { label -> String? in
            guard let trimmed = BlockSummary.trimmed(label), !BlockSummary.isDefaultWindowLabel(trimmed) else { return nil }
            return label
        }
        return WindowSummary(
            id: entry.id, sessionID: sessionID, label: label, layout: layout, focusedBlockID: entry.focusedBlockID,
            panes: panes)
    }

    /// The block is known (a terminal in a known session).
    func containsBlock(_ id: String) -> Bool { blocksByID[id] != nil }

    /// Blocks whose summarized status is `blocked`.
    public var blockedBlockIDs: Set<String> {
        Set(blocksByID.values.filter { BlockStatus.summarize($0.statuses)?.state == .blocked }.map(\.id))
    }
}

/// One listening socket of a terminal's programs (`terminal.ports`): its port, the address it is
/// bound to (an IP literal), and the program holding it as Rex labels a process (the first of
/// `script`, `argv0`, `name`, as a file name; `-zsh` is `zsh`), if known.
public struct PortInfo: Sendable, Hashable {
    public let port: Int
    public let address: String
    public let process: String?

    public init(port: Int, address: String, process: String?) {
        self.port = port
        self.address = address
        self.process = process
    }

    /// The addresses of local listeners, which a tunnel to the machine's loopback reaches.
    public static let localAddresses: Set<String> = ["127.0.0.1", "::1", "0.0.0.0", "::"]

    /// The TCP entries of a `terminal.ports` result or `ports_changed` payload, in Rex's order
    /// (by port, then address). Entries of another protocol or without a port are skipped.
    public static func parse(_ result: JSONValue) -> [PortInfo] {
        var processes: [Int: String] = [:]
        for process in result["processes"]?.arrayValue ?? [] {
            guard let pid = process["pid"]?.intValue else { continue }
            processes[pid] = label(process)
        }
        return (result["ports"]?.arrayValue ?? []).compactMap { entry in
            guard entry["protocol"]?.stringValue ?? "tcp" == "tcp", let port = entry["port"]?.intValue,
                (1...65535).contains(port), let address = entry["address"]?.stringValue
            else { return nil }
            return PortInfo(port: port, address: address, process: entry["pid"]?.intValue.flatMap { processes[$0] })
        }
    }

    /// A process as Rex says to label it: the first of `script`, `argv0`, `name` that is present,
    /// as a file name, without a login shell's dash.
    static func label(_ process: JSONValue) -> String? {
        for key in ["script", "argv0", "name"] {
            guard var text = process[key]?.stringValue?.trimmingCharacters(in: .whitespaces), !text.isEmpty
            else { continue }
            if text.contains("/") { text = (text as NSString).lastPathComponent }
            if text.hasPrefix("-") { text.removeFirst() }
            if !text.isEmpty { return text }
        }
        return nil
    }

    /// The local listeners of several blocks as one list, one entry per port (ascending): the
    /// address a tunnel dials (`127.0.0.1` when the port is bound on IPv4 or every address, else
    /// `::1`) and the first program named for it.
    public static func forwardable(_ lists: [[PortInfo]]) -> [ForwardablePort] {
        var byPort: [Int: (ipv4: Bool, process: String?)] = [:]
        for info in lists.joined() where localAddresses.contains(info.address) {
            let ipv4 = info.address == "127.0.0.1" || info.address == "0.0.0.0"
            let known = byPort[info.port]
            byPort[info.port] = ((known?.ipv4 ?? false) || ipv4, known?.process ?? info.process)
        }
        return byPort.keys.sorted().map { port in
            let entry = byPort[port]!
            return ForwardablePort(port: port, targetHost: entry.ipv4 ? "127.0.0.1" : "::1", process: entry.process)
        }
    }
}

/// A port a tunnel can reach on the block's machine.
public struct ForwardablePort: Sendable, Hashable, Identifiable {
    public let port: Int
    /// What the tunnel block dials: `127.0.0.1` or `::1`.
    public let targetHost: String
    public let process: String?
    public var id: Int { port }

    public init(port: Int, targetHost: String, process: String?) {
        self.port = port
        self.targetHost = targetHost
        self.process = process
    }
}
