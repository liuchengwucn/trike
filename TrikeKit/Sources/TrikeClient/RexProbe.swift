import Foundation
import TrikeProtocol

/// What answered at a machine's `/api/control` (Rex discovery).
public enum ProbeResult: Sendable, Equatable {
    /// A Rex server that let this client in (welcome, then `server.status`). `serverName`: the
    /// name `server.status` gives, if any (rev 31 gives none).
    case rex(serverName: String?)
    /// A Rex server that refused this client (only its owner may connect).
    case refused
    /// Anything else: connect error, TLS error, timeout, not `rex.control.v1`.
    case noAnswer
}

/// One discovery probe: hello → welcome → `server.status` → close 1000, through the endpoint's
/// proxy if it has one. Logs nothing (the endpoint's host is an address).
public enum RexProbe {
    public static let defaultTimeout: Duration = .seconds(8)

    /// Probes `endpoint` (a `ws://` / `wss://` base URL), all of it within `timeout` (a Tailscale
    /// HTTPS certificate is issued on the server's first visit, which can take seconds).
    ///
    /// How a refusal looks:
    /// - The reference (rev 31) says a server that does not let a caller in "answers every request
    ///   with status 403 and a JSON body such as `{"error": "..."}`". Network.framework fails a
    ///   rejected WebSocket upgrade the same way for every status (ECONNABORTED), so when the
    ///   upgrade fails, a plain `GET /api/control` on the same route reads the status: 403 with a
    ///   JSON object that has `error` → `.refused`.
    /// - A first control message of `type == "error"` is also taken as a refusal. No non-owner was
    ///   available to test against, so both are classified by these shapes only.
    ///
    /// `name`, `platform` and `version` go into the hello's `client` object (`kind: "app"`).
    /// Never throws; cancelling the calling task ends the probe at once with `.noAnswer`.
    public static func probe(
        endpoint: ServerEndpoint, timeout: Duration = defaultTimeout, name: String = "Trike",
        platform: String = "ios", version: String = "0.1.0"
    ) async -> ProbeResult {
        let deadline = ContinuousClock.now + timeout
        let hello = ControlClient.hello(
            kind: "app", name: name, platform: platform, version: version, reconnectToken: nil
        ).compactJSON
        switch await webSocketProbe(endpoint, hello: hello, until: deadline) {
        case .answered(let result):
            return result
        case .noMessage:
            guard !Task.isCancelled, ContinuousClock.now < deadline else { return .noAnswer }
            return await HTTPStatusProbe.isRefusal(endpoint, until: deadline) ? .refused : .noAnswer
        }
    }

    private enum WebSocketOutcome {
        case answered(ProbeResult)
        /// The socket failed before any message: an upgrade refused, a connect error, a timeout.
        case noMessage
    }

    private static func webSocketProbe(
        _ endpoint: ServerEndpoint, hello: String, until deadline: ContinuousClock.Instant
    ) async -> WebSocketOutcome {
        let socket: WebSocket
        do {
            socket = try WebSocket(
                url: endpoint.url("/api/control"), subprotocol: ControlClient.subprotocol, proxy: endpoint.proxy)
        } catch {
            return .answered(.noAnswer)
        }
        // The deadline and a cancellation close the socket, which fails the send/receive below.
        let timer = Task {
            try? await Task.sleep(until: deadline, clock: .continuous)
            if !Task.isCancelled { socket.close(.normalClosure) }
        }
        defer {
            timer.cancel()
            socket.close(.normalClosure)
        }
        return await withTaskCancellationHandler {
            await exchange(on: socket, hello: hello)
        } onCancel: {
            socket.close(.normalClosure)
        }
    }

    private static func exchange(on socket: WebSocket, hello: String) async -> WebSocketOutcome {
        let first: JSONValue
        do {
            try await socket.send(text: hello)
            guard case .string(let text) = try await socket.receive() else { return .answered(.noAnswer) }
            // The welcome carries a reconnect token: never log it.
            guard let parsed = try? JSONValue.parse(Data(text.utf8)) else { return .answered(.noAnswer) }
            first = parsed
        } catch {
            return .noMessage
        }
        switch first["type"]?.stringValue {
        case "welcome" where first["protocol"]?.stringValue == ControlClient.subprotocol:
            return .answered(.rex(serverName: await serverName(on: socket)))
        case "error":
            return .answered(.refused)
        default:
            return .answered(.noAnswer)
        }
    }

    /// `server.status`'s `name`, if the server answers with a non-empty one. Rev 31 has no such
    /// field (a newer server may); any failure is nil, since the welcome already proved Rex.
    private static func serverName(on socket: WebSocket) async -> String? {
        let request: JSONValue = ["type": "request", "id": "1", "method": "server.status"]
        do {
            try await socket.send(text: request.compactJSON)
            while true {
                guard case .string(let text) = try await socket.receive(),
                    let message = try? JSONValue.parse(Data(text.utf8))
                else { continue }
                guard message["type"]?.stringValue == "response", message["id"]?.stringValue == "1" else { continue }
                let name = message["payload"]?["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                return name?.isEmpty == false ? name : nil
            }
        } catch {
            return nil
        }
    }
}
