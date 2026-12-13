import Foundation
import Tailnet  // gomobile ObjC API: TailnetStart, TailnetNode
import TrikeClient

/// The node's state, decoded from the Go side's `State()` JSON.
public struct TailnetState: Sendable, Decodable, Equatable {
    public let backendState: String  // "NoState", "NeedsLogin", "Starting", "Running", "Stopped", …
    /// The login URL while the node needs a login. Secret: never log or persist it.
    public let authURL: String?
    /// The tailnet's name. Private: never log it.
    public let tailnet: String?
    public let selfName: String?
    /// The logged-in user's ID (0 before login). Optional so an older xcframework still decodes.
    public let selfUserID: Int64?
    public let selfIPs: [String]
    public let peers: [Peer]
    /// Why the backend could not be asked (then `backendState` is "NoState").
    public let error: String?

    public struct Peer: Sendable, Decodable, Equatable {
        public let name: String
        public let dnsName: String
        public let ips: [String]
        public let online: Bool
        /// The node owner's user ID. Optional so an older xcframework still decodes.
        public let userID: Int64?
    }

    public var running: Bool { backendState == "Running" }
    /// The node needs an interactive login, and the login URL is ready.
    public var needsLogin: Bool { backendState == "NeedsLogin" && !(authURL ?? "").isEmpty }
}

/// Printing or logging a state never shows the login URL or the tailnet name.
extension TailnetState: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String {
        "TailnetState(\(backendState), authURL: \(authURL == nil ? "none" : "<redacted>"), "
            + "tailnet: \(tailnet == nil ? "none" : "<redacted>"), \(peers.filter(\.online).count)/\(peers.count) peers online"
            + (error.map { ", error: \($0)" } ?? "") + ")"
    }
    public var debugDescription: String { description }
}

/// One disco ping: the path traffic takes to a peer.
public struct TailnetPing: Sendable, Decodable, Equatable {
    public let ok: Bool
    public let path: String?  // "direct", "peer-relay" or "derp"
    public let derpRegion: String?
    public let latencyMs: Double?
    public let error: String?
}

public struct TailnetError: Error, CustomStringConvertible {
    public let description: String
}

/// One in-process Tailscale node. All calls hop off the caller's executor (gomobile calls block):
/// the actor runs on its own serial dispatch queue, so a slow Go call never holds a thread of
/// Swift's cooperative pool.
public actor TailnetNode {
    // The Go node is thread-safe (its own mutex); nonisolated(unsafe) only so deinit can close it.
    // Everything else reaches it through the actor.
    nonisolated(unsafe) private let node: Tailnet.TailnetNode
    private let queue: DispatchSerialQueue

    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    /// Starts the node off the caller's thread (TailnetStart blocks while tsnet initialises), so
    /// the main actor never waits on Go. Poll `state()` for progress and the login URL.
    public static func start(directory: URL, hostname: String, ephemeral: Bool) async throws -> TailnetNode {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    continuation.resume(returning: try TailnetNode(directory: directory, hostname: hostname, ephemeral: ephemeral))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Starts the node with its state under `directory`, blocking the calling thread while tsnet
    /// initialises; prefer `start(directory:hostname:ephemeral:)`.
    public init(directory: URL, hostname: String, ephemeral: Bool) throws {
        var error: NSError?
        guard let node = TailnetStart(directory.path, hostname, ephemeral, &error) else {
            throw TailnetError(description: error?.localizedDescription ?? "tailnet: start failed")
        }
        self.node = node
        self.queue = DispatchSerialQueue(label: "trike.tailnet.node")
    }

    /// nil only if the Go side's JSON cannot be decoded.
    public func state() -> TailnetState? {
        try? JSONDecoder().decode(TailnetState.self, from: Data(node.state().utf8))
    }

    deinit {
        node.close()  // the Go side is idempotent and thread-safe
    }

    /// The loopback SOCKS5 proxy into the tailnet; nil if it is down. Its description hides
    /// the password.
    public func proxy() -> ProxySettings? {
        let port = node.proxyPort()
        guard port > 0 else { return nil }
        return ProxySettings(host: "127.0.0.1", port: port, username: node.proxyUsername(), password: node.proxyPassword())
    }

    /// One disco ping to a Tailscale IP, MagicDNS name or peer host name. Runs on a global queue,
    /// not the actor's: a ping waits up to `timeout`, and the health check and proxy calls a
    /// connect needs must not queue behind it (the Go node is thread-safe).
    public nonisolated func ping(_ target: String, timeout: Duration) async -> TailnetPing {
        let (seconds, attoseconds) = timeout.components
        let millis = max(1, Int(seconds) * 1000 + Int(attoseconds / 1_000_000_000_000_000))
        nonisolated(unsafe) let node = node  // thread-safe on the Go side
        let json = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: node.ping(target, timeoutMillis: millis))
            }
        }
        return (try? JSONDecoder().decode(TailnetPing.self, from: Data(json.utf8)))
            ?? TailnetPing(ok: false, path: nil, derpRegion: nil, latencyMs: nil, error: "bad ping result")
    }

    /// Rebind and restun. Call only when the network really changed.
    public func networkChanged() { node.networkChanged() }

    /// A new proxy listener on a new port, with new credentials.
    public func restartProxy() throws { try node.restartProxy() }

    /// The backend is Running and the proxy accepts a TCP connection.
    public func healthy() -> Bool { node.healthy() }

    public func logout() throws { try node.logout() }

    public func close() { node.close() }
}
