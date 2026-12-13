import Foundation

/// A SOCKS5 proxy the control and data connections go through (the in-app tailnet node's).
/// `password` is a secret: `description` leaves it (and the username) out.
public struct ProxySettings: Sendable, Hashable, CustomStringConvertible {
    public let host: String
    public let port: Int
    public let username: String
    public let password: String

    public init(host: String, port: Int, username: String, password: String) {
        self.host = host
        self.port = port
        self.username = username
        self.password = password
    }

    public var description: String { "SOCKS5 proxy" }
}

/// Where the Rex server listens, as a WebSocket base URL (ws://host:port or wss://host[:port]).
public struct ServerEndpoint: Sendable, CustomStringConvertible {
    public static let defaultLocalRelay = "ws://127.0.0.1:7297"

    public let base: String
    /// The SOCKS5 proxy to connect through; nil = direct.
    public var proxy: ProxySettings?

    public init(_ string: String) throws {
        guard let url = URL(string: string), let scheme = url.scheme, ["ws", "wss"].contains(scheme), url.host != nil
        else { throw InvalidEndpoint(value: string) }
        base = string.hasSuffix("/") ? String(string.dropLast()) : string
        proxy = nil
    }

    /// A copy that connects through `proxy` (nil = direct).
    public func with(proxy: ProxySettings?) -> ServerEndpoint {
        var copy = self
        copy.proxy = proxy
        return copy
    }

    func url(_ path: String) -> URL { URL(string: base + path)! }

    /// The scheme and port only (`wss://<hidden>:7297`): the host is an address, which must never
    /// reach a log, nor the proxy or its credentials. `base` has the whole URL for the places
    /// that show it on purpose.
    public var description: String {
        let url = URL(string: base)
        let scheme = url?.scheme ?? "ws"
        return "\(scheme)://<hidden>" + (url?.port.map { ":\($0)" } ?? "")
    }
}
