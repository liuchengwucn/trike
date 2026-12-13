import Foundation
import TrikeProtocol

/// The server answered a request with an `error`.
public struct RexError: Error, CustomStringConvertible, Sendable {
    public let method: String
    public let code: String
    public let message: String
    public let status: Int?

    init(method: String, error: JSONValue) {
        self.method = method
        code = error["code"]?.stringValue ?? "unknown"
        message = error["message"]?.stringValue ?? ""
        status = error["status"]?.intValue
    }

    public var description: String { "\(method): \(code): \(message)" }
}

/// A WebSocket closed (or failed). `code` is the WebSocket close code, 0 if none was received.
public struct ConnectionClosed: Error, CustomStringConvertible, Sendable {
    public let code: Int
    public let reason: String?
    public let underlying: String
    /// The system's error under a failed connection as its domain and code only ("posix 61",
    /// "dns -65554", "tls -9808"); nil when there was none. Safe to log (`TrikeLog.describe`).
    public let systemError: String?

    public init(code: Int, reason: String?, underlying: String, systemError: String? = nil) {
        self.code = code
        self.reason = reason
        self.underlying = underlying
        self.systemError = systemError
    }

    public var description: String { "connection closed: \(code) \(reason ?? "") (\(underlying))" }
}

public struct RequestTimedOut: Error, CustomStringConvertible, Sendable {
    public let method: String
    public init(method: String) { self.method = method }
    public var description: String { "\(method): no response in time" }
}

/// The server answered a data HELLO or RESUME with REJECT.
public struct DataRejected: Error, CustomStringConvertible, Sendable {
    public let code: UInt8
    public init(code: UInt8) { self.code = code }
    public var description: String {
        String(format: "data handshake rejected: 0x%02x ", code) + DataHandshake.describeReject(code)
    }
}

public struct InvalidEndpoint: Error, CustomStringConvertible, Sendable {
    public let value: String
    public var description: String { "invalid endpoint \(value); use ws://host:port or wss://host[:port]" }
}

/// A request is larger than the server's `limits.max_message_bytes` (from the welcome); it was not sent.
public struct MessageTooLarge: Error, CustomStringConvertible, Sendable {
    public let method: String
    public let bytes: Int
    public let limit: Int
    public init(method: String, bytes: Int, limit: Int) {
        self.method = method
        self.bytes = bytes
        self.limit = limit
    }
    public var description: String { "\(method): request is \(bytes) bytes, over the server's limit of \(limit)" }
}
