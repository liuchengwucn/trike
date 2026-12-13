import Foundation
import Testing

@testable import TrikeSession

private final class DictionaryBox: KeyValueBox {
    var values: [String: Any] = [:]
    var writes = 0
    func string(forKey key: String) -> String? { values[key] as? String }
    func set(_ value: Any?, forKey key: String) {
        writes += 1
        values[key] = value
    }
}

@Test func legacyEndpointMigratesOnce() throws {
    let box = DictionaryBox()
    box.values[HostStore.legacyEndpointKey] = "ws://127.0.0.1:7297"
    let first = HostStore.load(from: box)
    #expect(first.count == 1)
    let host = try #require(first.first)
    #expect(host.name == "Mac")
    #expect(host.address == "ws://127.0.0.1:7297")
    #expect(host.route == .system)
    #expect(host.monitored)
    #expect(box.values[HostStore.key] != nil)
    #expect(box.values[HostStore.legacyEndpointKey] as? String == "ws://127.0.0.1:7297")

    // The second load reads the saved list: same host (same ID), nothing written again.
    let writes = box.writes
    #expect(HostStore.load(from: box) == first)
    #expect(box.writes == writes)

    // Once the list exists, even an emptied list is not re-migrated.
    HostStore.save([], to: box)
    #expect(HostStore.load(from: box).isEmpty)
}

@Test func unparsableOrMissingLegacyEndpointGivesNoHosts() {
    let box = DictionaryBox()
    #expect(HostStore.load(from: box).isEmpty)
    box.values[HostStore.legacyEndpointKey] = "  "
    #expect(HostStore.load(from: box).isEmpty)
    #expect(box.values[HostStore.key] == nil)
}

@Test func hostsRoundTrip() {
    let box = DictionaryBox()
    let hosts = [
        TrikeSession.Host(name: "Mac", address: "wss://mac.example:443", route: .system, monitored: true),
        TrikeSession.Host(name: "Studio", address: "ws://studio:7297", route: .tailnet, monitored: false),
    ]
    HostStore.save(hosts, to: box)
    #expect(HostStore.load(from: box) == hosts)
}

@Test func invalidJSONLoadsEmpty() {
    let box = DictionaryBox()
    box.values[HostStore.key] = "{not json"
    box.values[HostStore.legacyEndpointKey] = "ws://127.0.0.1:7297"
    #expect(HostStore.load(from: box).isEmpty)
}
