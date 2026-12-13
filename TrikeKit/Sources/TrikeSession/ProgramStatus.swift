import Foundation
import TrikeProtocol

/// What a program in a terminal says it is doing (OSC 7501, `program_status`). Ordered by how
/// much it needs the user: `blocked` first. Unknown values count as `idle` (as the API says).
public enum ProgramState: Int, Sendable, Hashable, Comparable {
    case idle = 0, done, working, error, blocked

    public init(_ raw: String?) {
        switch raw {
        case "done": self = .done
        case "working": self = .working
        case "error": self = .error
        case "blocked": self = .blocked
        default: self = .idle
        }
    }

    public static func < (a: ProgramState, b: ProgramState) -> Bool { a.rawValue < b.rawValue }
}

/// What a blocked program waits for; unknown values are treated as absent.
public enum BlockedKind: String, Sendable, Hashable {
    case permission, question, auth
}

/// One status record (`program_status` / `program_status_changed`).
public struct ProgramStatus: Sendable, Hashable {
    public var state: ProgramState
    public var kind: BlockedKind?
    public var msg: String?
    public var title: String?
    public var progress: Int?
    /// The record's `effective_app`, else its `app` (`claude-code`, `antigravity`; right even when
    /// the program runs inside ssh).
    public var app: String?
    /// When the program last reported (`updated_at`: an RFC 3339 string or Unix milliseconds).
    public var updatedAt: Date?

    public init(
        state: ProgramState, kind: BlockedKind? = nil, msg: String? = nil, title: String? = nil, progress: Int? = nil,
        app: String? = nil, updatedAt: Date? = nil
    ) {
        self.state = state
        self.kind = kind
        self.msg = msg
        self.title = title
        self.progress = progress
        self.app = app
        self.updatedAt = updatedAt
    }

    public init(record: JSONValue) {
        self.init(
            state: ProgramState(record["state"]?.stringValue),
            kind: record["kind"]?.stringValue.flatMap(BlockedKind.init(rawValue:)),
            msg: Self.text(record["msg"]), title: Self.text(record["title"]),
            progress: record["progress"]?.intValue.flatMap { (0...100).contains($0) ? $0 : nil },
            app: Self.text(record["effective_app"]) ?? Self.text(record["app"]),
            updatedAt: Self.date(record["updated_at"]))
    }

    private static func text(_ value: JSONValue?) -> String? {
        guard let text = value?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty
        else { return nil }
        return text
    }

    /// An RFC 3339 string (with or without fractional seconds) or Unix milliseconds.
    static func date(_ value: JSONValue?) -> Date? {
        switch value {
        case .number(let milliseconds)? where milliseconds.isFinite:
            return Date(timeIntervalSince1970: milliseconds / 1000)
        case .string(let text)?:
            if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text) { return date }
            return try? Date.ISO8601FormatStyle().parse(text)
        default:
            return nil
        }
    }
}

/// A block's status for the UI: its most urgent non-idle record.
public struct BlockStatus: Sendable, Hashable {
    public var state: ProgramState
    public var kind: BlockedKind?
    /// The record's `msg`, else its `title` (shown as plain text, never interpreted).
    public var text: String?
    public var progress: Int?
    /// The record's `msg` only, never its title. Identifies a request (`AttentionLedger`), since
    /// programs animate their title while they wait.
    public var message: String?
    /// The newest `updated_at` among the block's records.
    public var updatedAt: Date?

    public init(
        state: ProgramState, kind: BlockedKind? = nil, text: String? = nil, progress: Int? = nil,
        message: String? = nil, updatedAt: Date? = nil
    ) {
        self.state = state
        self.kind = kind
        self.text = text
        self.progress = progress
        self.message = message
        self.updatedAt = updatedAt
    }

    /// The most urgent record (`blocked` > `error` > `working` > `done`); among equals the one with
    /// the smallest ID (the root record, `""`, first). Nil when there is none or all are idle.
    public static func summarize(_ records: [String: ProgramStatus]) -> BlockStatus? {
        var best: ProgramStatus?
        for (_, record) in records.sorted(by: { $0.key < $1.key }) where record.state != .idle {
            if best == nil || record.state > best!.state { best = record }
        }
        guard let best else { return nil }
        return BlockStatus(
            state: best.state, kind: best.kind, text: best.msg ?? best.title, progress: best.progress,
            message: best.msg, updatedAt: records.values.compactMap(\.updatedAt).max())
    }
}

/// How many blocks of a session are in each state that the session row shows.
public struct StatusCounts: Sendable, Hashable {
    public var blocked = 0
    public var working = 0
    public var error = 0
    public init(blocked: Int = 0, working: Int = 0, error: Int = 0) {
        self.blocked = blocked
        self.working = working
        self.error = error
    }
    public var isEmpty: Bool { blocked == 0 && working == 0 && error == 0 }
}

/// Finds blocks that have just become blocked (for the banner). After a full sync the current set
/// is adopted quietly: blocks already waiting when we (re)connected are not news.
public struct BlockedWatcher: Sendable {
    private var known: Set<String> = []
    public init() {}

    public mutating func update(blocked: Set<String>, quiet: Bool) -> Set<String> {
        let fresh = blocked.subtracting(known)
        known = blocked
        return quiet ? [] : fresh
    }
}
