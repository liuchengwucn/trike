import Foundation
import Network
import Synchronization
import TrikeProtocol

/// A plain HTTP/1.1 `GET /api/control` over the endpoint's route (TLS for `wss`, the SOCKS5
/// proxy if any), to read the status a refused WebSocket upgrade hides (`RexProbe`).
final class HTTPStatusProbe: Sendable {
    static let maxResponseBytes = 16 << 10

    /// True if the server answers 403 with a JSON body that has `error` (how Rex refuses a caller
    /// its access rules don't allow). At the deadline, what has arrived so far is judged.
    static func isRefusal(_ endpoint: ServerEndpoint, until deadline: ContinuousClock.Instant) async -> Bool {
        let url = endpoint.url("/api/control")
        guard let host = url.host, !host.isEmpty else { return false }
        let tls = url.scheme == "wss"
        guard let rawPort = UInt16(exactly: url.port ?? (tls ? 443 : 80)), rawPort > 0,
            let port = NWEndpoint.Port(rawValue: rawPort)
        else { return false }
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = WebSocket.connectTimeout
        let parameters = NWParameters(tls: tls ? NWProtocolTLS.Options() : nil, tcp: tcp)
        if let proxy = endpoint.proxy {
            guard let privacy = try? WebSocket.privacyContext(for: proxy) else { return false }
            parameters.setPrivacyContext(privacy)
        }
        let path = url.path(percentEncoded: true).isEmpty ? "/" : url.path(percentEncoded: true)
        let hostHeader = (host.contains(":") ? "[\(host)]" : host) + (url.port.map { ":\($0)" } ?? "")
        let request =
            "GET \(path) HTTP/1.1\r\nHost: \(hostHeader)\r\nAccept: application/json\r\n"
            + "User-Agent: Trike\r\nConnection: close\r\n\r\n"
        let probe = HTTPStatusProbe(connection: NWConnection(host: NWEndpoint.Host(host), port: port, using: parameters))
        let timer = Task {
            try? await Task.sleep(until: deadline, clock: .continuous)
            if !Task.isCancelled { probe.finishWithWhatWasRead() }
        }
        defer { timer.cancel() }
        let response = await withTaskCancellationHandler {
            await probe.run(request: Data(request.utf8))
        } onCancel: {
            probe.finish(nil)
        }
        guard let response else { return false }
        return isRefusal(response)
    }

    // MARK: parsing (pure)

    /// A raw response's status, headers (names lowercased) and body; nil until the head is complete.
    static func parse(_ response: Data) -> (status: Int, headers: [String: String], body: Data)? {
        guard let end = response.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let lines = String(decoding: response[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let statusLine = lines.first?.split(separator: " ", maxSplits: 2) ?? []
        guard statusLine.count >= 2, statusLine[0].hasPrefix("HTTP/1."), let status = Int(statusLine[1]) else {
            return nil
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()] =
                line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return (status, headers, Data(response[end.upperBound...]))
    }

    /// 403 with a body that is a JSON object with `error`. A body that is not JSON as it stands
    /// (chunked, or cut off by the deadline or the size cap) counts if it is JSON by its
    /// `Content-Type`, or starts with `{` (after a chunk-size line), and its bytes hold `"error"`.
    static func isRefusal(_ response: Data) -> Bool {
        guard let (status, headers, body) = parse(response), status == 403 else { return false }
        if let json = try? JSONValue.parse(body) {
            guard case .object(let object) = json else { return false }
            return object["error"] != nil
        }
        let jsonType = headers["content-type"]?.lowercased().contains("json") ?? false
        guard jsonType || startsLikeAnObject(body) else { return false }
        return body.range(of: Data(#""error""#.utf8)) != nil
    }

    /// The body starts with `{`, or with a chunk-size line and then `{`.
    private static func startsLikeAnObject(_ body: Data) -> Bool {
        let text = String(decoding: body.prefix(64), as: UTF8.self)
        if text.drop(while: \.isWhitespace).first == "{" { return true }
        guard let lineEnd = text.range(of: "\r\n") else { return false }
        let size = text[..<lineEnd.lowerBound].split(separator: ";").first ?? ""
        guard !size.isEmpty, size.allSatisfy(\.isHexDigit) else { return false }
        return text[lineEnd.upperBound...].drop(while: \.isWhitespace).first == "{"
    }

    /// The head and `Content-Length` bytes of body have arrived: nothing more to wait for.
    static func isComplete(_ response: Data) -> Bool {
        guard let (_, headers, body) = parse(response), let length = headers["content-length"].flatMap(Int.init)
        else { return false }
        return body.count >= length
    }

    // MARK: connection

    private struct State {
        var continuation: CheckedContinuation<Data?, Never>?
        var result: Data??
        var buffer = Data()
    }

    private let connection: NWConnection
    private let queue = DispatchQueue(label: "trike.rex-probe")
    private let state = Mutex(State())

    private init(connection: NWConnection) {
        self.connection = connection
    }

    /// Sends `request` and reads until the response is complete, the server closes, the cap, or
    /// `finish`.
    func run(request: Data) async -> Data? {
        await withCheckedContinuation { continuation in
            let done = state.withLock { s -> Data?? in
                if let result = s.result { return result }
                s.continuation = continuation
                return nil
            }
            if let done {
                continuation.resume(returning: done)
                return
            }
            connection.stateUpdateHandler = { [weak self] new in
                switch new {
                case .ready:
                    self?.send(request)
                case .waiting, .failed:
                    // .waiting would retry when the network changes: give up instead.
                    self?.finish(nil)
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }
    }

    private func send(_ request: Data) {
        connection.send(
            content: request,
            completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                if error != nil {
                    finish(nil)
                } else {
                    read()
                }
            })
    }

    private func read() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.maxResponseBytes) {
            [weak self] content, _, isComplete, error in
            guard let self else { return }
            let buffer = state.withLock { s -> Data in
                if let content { s.buffer.append(content) }
                return s.buffer
            }
            if isComplete || error != nil || buffer.count >= Self.maxResponseBytes || Self.isComplete(buffer) {
                finish(buffer.isEmpty ? nil : buffer)
            } else {
                read()
            }
        }
    }

    /// The deadline: settles with the bytes read so far (the head may be complete).
    func finishWithWhatWasRead() {
        let buffer = state.withLock { $0.buffer }
        finish(buffer.isEmpty ? nil : buffer)
    }

    /// Settles the probe once (later calls do nothing) and cancels the connection.
    func finish(_ result: Data?) {
        let continuation = state.withLock { s -> CheckedContinuation<Data?, Never>? in
            guard s.result == nil else { return nil }
            s.result = .some(result)
            defer { s.continuation = nil }
            return s.continuation
        }
        connection.cancel()
        continuation?.resume(returning: result)
    }
}
