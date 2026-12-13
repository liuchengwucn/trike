import Foundation
import Network
import Testing

@testable import TrikeClient

private let proxy = ProxySettings(host: "127.0.0.1", port: 1080, username: "u", password: "secret-password")

@Test func endpointDescriptionLeavesOutTheProxy() throws {
    let endpoint = try ServerEndpoint("wss://h.example").with(proxy: proxy)
    #expect(endpoint.description == "wss://<hidden>")
    #expect(try ServerEndpoint("ws://100.64.0.1:7297").description == "ws://<hidden>:7297")
    #expect(!String(describing: endpoint).contains("secret-password"))
    #expect(!String(describing: proxy).contains("secret-password"))
}

@Test func endpointProxyRoundTrips() throws {
    let direct = try ServerEndpoint("wss://h.example/")
    #expect(direct.proxy == nil)
    let proxied = direct.with(proxy: proxy)
    #expect(proxied.proxy == proxy)
    #expect(proxied.base == direct.base)
    #expect(direct.proxy == nil)  // a copy: the original is unchanged
    #expect(proxied.with(proxy: nil).proxy == nil)
}

@Test func oversizedRequestIsRefused() throws {
    let data = Data(repeating: 0x61, count: 101)
    #expect(throws: Never.self) { try ControlClient.checkSize(data, limit: nil, method: "m") }
    #expect(throws: Never.self) { try ControlClient.checkSize(data, limit: 101, method: "m") }
    do {
        try ControlClient.checkSize(data, limit: 100, method: "terminal.write")
        Issue.record("no MessageTooLarge")
    } catch let error as MessageTooLarge {
        #expect(error.method == "terminal.write")
        #expect(error.bytes == 101)
        #expect(error.limit == 100)
    }
}

/// A TCP server on 127.0.0.1 standing in for a SOCKS5 proxy: counts the connections it accepts
/// and never answers them.
final class ProxyStandIn: @unchecked Sendable {
    private let listener: NWListener
    private let lock = NSLock()
    private var accepted: [NWConnection] = []

    var acceptedCount: Int { lock.withLock { accepted.count } }

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [self] connection in
            lock.withLock { accepted.append(connection) }
            connection.start(queue: .global())
        }
        listener.start(queue: .global())
        while (listener.port?.rawValue ?? 0) == 0 { try await Task.sleep(for: .milliseconds(10)) }
        return listener.port?.rawValue ?? 0
    }

    func stop() {
        listener.cancel()
        for connection in lock.withLock({ accepted }) { connection.cancel() }
    }
}

/// TEST-NET-1 (RFC 5737): never routed. Network.framework sends loopback destinations straight
/// past a proxy, so the proxy tests need a destination that is not 127.0.0.1 or localhost.
private let unroutable = "ws://192.0.2.1:80"

@Test func proxiedConnectionsGoThroughTheProxy() async throws {
    let proxyServer = try ProxyStandIn()
    let proxyPort = try await proxyServer.start()
    defer { proxyServer.stop() }
    let endpoint = try ServerEndpoint(unroutable)
        .with(proxy: ProxySettings(host: "127.0.0.1", port: Int(proxyPort), username: "u", password: "p"))
    await #expect(throws: RequestTimedOut.self) {
        _ = try await ControlClient.connect(to: endpoint, timeout: .milliseconds(800))
    }
    #expect(proxyServer.acceptedCount == 1)
    let data = DataClient(endpoint: endpoint, handshakeTimeout: .milliseconds(800))
    await #expect(throws: RequestTimedOut.self) { try await data.open(ticket: "AAAAAAAAAAAAAAAAAAAAAA") }
    #expect(proxyServer.acceptedCount == 2)
}

@Test func deadProxyFailsWithoutGoingDirect() async throws {
    // A port that was just listening and is now closed: the proxy refuses every connection.
    let gone = try SilentServer()
    let closedPort = try await gone.start()
    gone.stop()
    let endpoint = try ServerEndpoint(unroutable)
        .with(proxy: ProxySettings(host: "127.0.0.1", port: Int(closedPort), username: "u", password: "p"))
    // Going direct to an unroutable address would hang until the handshake timeout; a refused
    // proxy with no failover ends the connect at once.
    let start = ContinuousClock.now
    await #expect(throws: ConnectionClosed.self) {
        _ = try await ControlClient.connect(to: endpoint, timeout: .seconds(5))
    }
    #expect(ContinuousClock.now - start < .seconds(2))
}

@Test func outOfRangeProxyPortIsRejectedUpFront() async throws {
    for bad in [0, -1, 70000] {
        let endpoint = try ServerEndpoint("ws://127.0.0.1:1")
            .with(proxy: ProxySettings(host: "127.0.0.1", port: bad, username: "u", password: "p"))
        await #expect(throws: InvalidEndpoint.self) { _ = try await ControlClient.connect(to: endpoint) }
        await #expect(throws: InvalidEndpoint.self) {
            try await DataClient(endpoint: endpoint).open(ticket: "AAAAAAAAAAAAAAAAAAAAAA")
        }
    }
}
