import Foundation
import Network
import Testing

@testable import TrikeClient

/// An HTTP server on 127.0.0.1 that answers every request with `status` and `body`, then closes;
/// a WebSocket upgrade gets the same answer (as Rex refuses a caller it does not let in).
final class StatusServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "status-server")
    private let response: Data

    init(status: String, body: String) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        response = Data(
            ("HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n"
                + "Connection: close\r\n\r\n\(body)").utf8)
    }

    func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [self] connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [self] _, _, _, _ in
                connection.send(
                    content: response, isComplete: true,
                    completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: queue)
        while (listener.port?.rawValue ?? 0) == 0 { try await Task.sleep(for: .milliseconds(10)) }
        return listener.port?.rawValue ?? 0
    }

    func stop() { listener.cancel() }
}

@Test func probeFindsRexByItsWelcome() async throws {
    let server = try WelcomeServer()
    let port = try await server.start()
    defer { server.stop() }
    // The fake answers server.status with another welcome, never a response: no server name, once
    // the deadline closes the socket.
    let result = await RexProbe.probe(endpoint: try ServerEndpoint("ws://127.0.0.1:\(port)"), timeout: .seconds(1))
    #expect(result == .rex(serverName: nil))
    let deadline = ContinuousClock.now + .seconds(2)
    while server.closeCodes.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
    #expect(server.closeCodes == [1000])
}

@Test func probeTakesAnErrorFirstMessageAsRefused() async throws {
    let server = try WelcomeServer(reply: #"{"type":"error","error":{"code":"forbidden","message":"no"}}"#)
    let port = try await server.start()
    defer { server.stop() }
    let result = await RexProbe.probe(endpoint: try ServerEndpoint("ws://127.0.0.1:\(port)"), timeout: .seconds(5))
    #expect(result == .refused)
}

@Test func aCancelledProbeEndsPromptly() async throws {
    let server = try SilentServer()
    let port = try await server.start()
    defer { server.stop() }
    let endpoint = try ServerEndpoint("ws://127.0.0.1:\(port)")
    let start = ContinuousClock.now
    let probe = Task { await RexProbe.probe(endpoint: endpoint, timeout: .seconds(30)) }
    try await Task.sleep(for: .milliseconds(200))
    probe.cancel()
    #expect(await probe.value == .noAnswer)
    #expect(ContinuousClock.now - start < .seconds(3))
}

@Test func probeTakesA403WithAnErrorBodyAsRefused() async throws {
    let server = try StatusServer(status: "403 Forbidden", body: #"{"error":"tailscale user not allowed"}"#)
    let port = try await server.start()
    defer { server.stop() }
    let result = await RexProbe.probe(endpoint: try ServerEndpoint("ws://127.0.0.1:\(port)"), timeout: .seconds(5))
    #expect(result == .refused)
}

@Test func probeTakesOtherHTTPAnswersAsNoAnswer() async throws {
    for (status, body) in [("404 Not Found", #"{"error":"not found"}"#), ("403 Forbidden", "<html>no</html>")] {
        let server = try StatusServer(status: status, body: body)
        let port = try await server.start()
        defer { server.stop() }
        let result = await RexProbe.probe(endpoint: try ServerEndpoint("ws://127.0.0.1:\(port)"), timeout: .seconds(5))
        #expect(result == .noAnswer, "\(status)")
    }
}

@Test func probeOfASilentServerEndsAtItsDeadline() async throws {
    let server = try SilentServer()
    let port = try await server.start()
    defer { server.stop() }
    let start = ContinuousClock.now
    let result = await RexProbe.probe(
        endpoint: try ServerEndpoint("ws://127.0.0.1:\(port)"), timeout: .milliseconds(500))
    #expect(result == .noAnswer)
    #expect(ContinuousClock.now - start < .seconds(3))
}

@Test func probeOfAClosedPortIsNoAnswer() async throws {
    // A port that was just free: nothing listens there.
    let server = try SilentServer()
    let port = try await server.start()
    server.stop()
    try await Task.sleep(for: .milliseconds(100))
    let result = await RexProbe.probe(endpoint: try ServerEndpoint("ws://127.0.0.1:\(port)"), timeout: .seconds(3))
    #expect(result == .noAnswer)
}

@Test func refusalNeedsA403AndAJSONErrorObject() {
    func response(_ head: String, _ body: String) -> Data { Data("\(head)\r\nX: y\r\n\r\n\(body)".utf8) }
    #expect(HTTPStatusProbe.isRefusal(response("HTTP/1.1 403 Forbidden", #"{"error":"no"}"#)))
    #expect(HTTPStatusProbe.isRefusal(response("HTTP/1.0 403", #"{"error":"no","more":1}"#)))
    #expect(!HTTPStatusProbe.isRefusal(response("HTTP/1.1 404 Not Found", #"{"error":"no"}"#)))
    #expect(!HTTPStatusProbe.isRefusal(response("HTTP/1.1 403 Forbidden", #"{"message":"no"}"#)))
    #expect(!HTTPStatusProbe.isRefusal(response("HTTP/1.1 403 Forbidden", #"["error"]"#)))
    #expect(!HTTPStatusProbe.isRefusal(response("HTTP/1.1 403 Forbidden", "forbidden")))
    #expect(!HTTPStatusProbe.isRefusal(Data("HTTP/1.1 403 Forbidden\r\n".utf8)))  // no end of head
    // A chunked body, and one cut off by the deadline: the raw bytes hold "error".
    let chunked = "HTTP/1.1 403 Forbidden\r\nTransfer-Encoding: chunked\r\n\r\n10\r\n{\"error\":\"no\"}\r\n0\r\n\r\n"
    #expect(HTTPStatusProbe.isRefusal(Data(chunked.utf8)))
    #expect(HTTPStatusProbe.isRefusal(response("HTTP/1.1 403 Forbidden", #"{"error":"tailsc"#)))
    #expect(!HTTPStatusProbe.isRefusal(response("HTTP/1.1 404 Not Found", #"{"error":"tailsc"#)))
    // Not JSON by its type nor its first byte: "error" in the text does not count.
    #expect(!HTTPStatusProbe.isRefusal(response("HTTP/1.1 403 Forbidden", #"<p>"error"</p>"#)))
    #expect(HTTPStatusProbe.isRefusal(Data("HTTP/1.1 403 Forbidden\r\nContent-Type: application/json\r\n\r\n[{\"error\"".utf8)))
}

@Test func responseIsCompleteOnceItsContentLengthArrived() {
    let head = "HTTP/1.1 403 Forbidden\r\nContent-Length: 14\r\n\r\n"
    #expect(!HTTPStatusProbe.isComplete(Data(head.utf8)))
    #expect(!HTTPStatusProbe.isComplete(Data((head + #"{"error":"#).utf8)))
    #expect(HTTPStatusProbe.isComplete(Data((head + #"{"error":"no"}"#).utf8)))
    #expect(!HTTPStatusProbe.isComplete(Data("HTTP/1.1 403 Forbidden\r\n\r\n{}".utf8)))  // no length: read to the end
}

