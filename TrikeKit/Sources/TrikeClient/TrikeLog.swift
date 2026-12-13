import Foundation
import Network
import Synchronization
import TrikeProtocol

/// Where TrikeKit's diagnostic lines go: the app's rolling log (`Log.swift`). TrikeKit only
/// produces the lines.
///
/// Every line is a short, fixed English phrase plus IDs (Rex's session, window and block UUIDs,
/// a host's local tag) and numbers (close codes, sizes, durations). Never a token, a ticket, a
/// password, an address or host name, a title, a path, a file name or terminal content: the
/// report redacts addresses again (`Redaction`), but the lines must not rely on that.
public protocol LogSink: Sendable {
    func log(_ category: String, _ message: String)
}

/// The process-wide log: set the sink once at app start. Without a sink, lines go nowhere (the
/// CLI, tests).
public enum TrikeLog {
    private struct State: Sendable {
        var sink: (any LogSink)?
        var recording = false
    }

    private static let state = Mutex(State())

    /// The sink every line goes to; nil drops them.
    public static var sink: (any LogSink)? {
        get { state.withLock { $0.sink } }
        set { state.withLock { $0.sink = newValue } }
    }

    /// "Recording" mode (Settings → Diagnostics): `detail` lines go out too.
    public static var recording: Bool {
        get { state.withLock { $0.recording } }
        set { state.withLock { $0.recording = newValue } }
    }

    /// A line for the rolling log. `message` must follow the rules on `LogSink`.
    public static func log(_ category: String, _ message: String) {
        sink?.log(category, message)
    }

    /// A line only while recording (per-message sizes, state transitions): `message` is not even
    /// built otherwise.
    public static func detail(_ category: String, _ message: @autoclosure () -> String) {
        let sink = state.withLock { $0.recording ? $0.sink : nil }
        sink?.log(category, message())
    }

    /// An error as a log line may carry it: its kind and codes only. The errors' own descriptions
    /// can hold addresses (a URL error), server text or terminal content (a parser error's
    /// preview), so they are never used.
    public static func describe(_ error: any Error) -> String {
        if let error = error as? any LogDescribable { return error.logDescription }
        switch error {
        case is CancellationError: return "cancelled"
        case is ProtocolViolation: return "protocol violation"
        case let error as URLError: return "url error \(error.errorCode)"
        case let error as NWError: return WebSocket.systemCode(error)
        default:
            let error = error as NSError
            return "\(error.domain) \(error.code)"
        }
    }

    /// The last 8 characters of an ID (a block's, a window's, a host's): enough to tell them apart
    /// in a log. The end, not the start: Rex's IDs are `block:<UUIDv7>`, whose first digits are a
    /// timestamp that IDs made together share.
    public static func short(_ id: String) -> String { String(id.suffix(8)) }
}

/// An error that can say what it is without leaking anything (see `TrikeLog.describe`).
public protocol LogDescribable {
    var logDescription: String { get }
}

extension RexError: LogDescribable {
    /// The method and Rex's error code; never the message (it can quote a path or a name).
    public var logDescription: String { "rex error \(code) on \(method)" }
}

extension ConnectionClosed: LogDescribable {
    /// The close code only: `reason` is the server's text, `underlying` can be a system error's.
    public var logDescription: String { "closed with code \(code)" + (systemError.map { " (\($0))" } ?? "") }
}

extension RequestTimedOut: LogDescribable {
    public var logDescription: String { "no response to \(method)" }
}

extension DataRejected: LogDescribable {
    public var logDescription: String { String(format: "data handshake rejected 0x%02x", code) }
}

extension InvalidEndpoint: LogDescribable {
    public var logDescription: String { "invalid endpoint" }
}

extension MessageTooLarge: LogDescribable {
    public var logDescription: String { "request over the size limit (\(bytes) > \(limit) bytes) on \(method)" }
}
