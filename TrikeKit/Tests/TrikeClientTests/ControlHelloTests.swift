import Testing
import TrikeProtocol
@testable import TrikeClient

@Test func helloCarriesTheTokenOnlyWhenGiven() {
    let fresh = ControlClient.hello(kind: "app", name: "Trike", platform: "ios", version: "1.0", reconnectToken: nil)
    #expect(fresh["reconnect_token"] == nil)
    #expect(fresh["client"]?["kind"]?.stringValue == "app")
    let token = String(repeating: "t", count: 64)
    let resumed = ControlClient.hello(kind: "app", name: "Trike", platform: "ios", version: "1.0", reconnectToken: token)
    #expect(resumed["reconnect_token"]?.stringValue == token)
    #expect(resumed.compactJSON.utf8.count < ControlClient.maxHelloBytes)
}

@Test func helloAsksForTheMinimumRevision() {
    let hello = ControlClient.hello(kind: "cli", name: "trike-cli", platform: "macos", version: "0.1.0", reconnectToken: nil)
    #expect(hello["api_min_revision"]?.intValue == 31)
    #expect(hello["api_revision"]?.intValue == 31)
}
