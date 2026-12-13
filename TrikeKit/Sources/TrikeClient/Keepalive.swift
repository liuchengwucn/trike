import Foundation
import Synchronization

/// Client-side WebSocket keepalive: a ping once nothing has arrived for `interval`; if neither its
/// pong nor any other frame comes within `timeout`, the connection is taken as dead. A dead
/// network (airplane mode) is otherwise only noticed by the next request. It cannot keep a flow
/// alive through a VPN that drops connections while the device is idle (some proxy apps' Tailscale
/// low-power modes do), whatever the traffic.
struct Keepalive: Sendable {
    var interval: Duration
    var timeout: Duration

    /// A dead connection is noticed within about 10 s of the last frame.
    static let standard = Keepalive(interval: .seconds(5), timeout: .seconds(5))
}

extension Duration {
    /// For DispatchQueue deadlines.
    var timeInterval: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}

/// One ping's outcome, settled once by whichever of the pong, an error or the timer comes first.
final class PingOutcome: Sendable {
    private struct State {
        var continuation: CheckedContinuation<Bool, Never>?
        var result: Bool?
    }
    private let state = Mutex(State())

    /// Waits for the outcome (at once if it is already settled).
    func wait() async -> Bool {
        await withCheckedContinuation { continuation in
            let settled = state.withLock { s -> Bool? in
                if let result = s.result { return result }
                s.continuation = continuation
                return nil
            }
            if let settled { continuation.resume(returning: settled) }
        }
    }

    func settle(_ result: Bool) {
        let continuation = state.withLock { s -> CheckedContinuation<Bool, Never>? in
            guard s.result == nil else { return nil }
            s.result = result
            defer { s.continuation = nil }
            return s.continuation
        }
        continuation?.resume(returning: result)
    }
}
