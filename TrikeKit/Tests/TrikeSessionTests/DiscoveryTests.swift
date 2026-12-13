import Foundation
import Testing
import TrikeClient

@testable import TrikeSession

private func peer(_ name: String, user: Int64 = 1, online: Bool = true, ips: [String] = []) -> TailnetPeer {
    TailnetPeer(name: name, dnsName: "\(name).tail0.ts.net", userID: user, online: online, ips: ips)
}

@Test func candidatesKeepOnlyTheSameUsersOnlinePeers() {
    let peers = [peer("mac-rex"), peer("theirs-rex", user: 2), peer("sleeping-rex", online: false), peer("box")]
    let names = Discovery.candidates(peers: peers, selfUserID: 1, existingHosts: []).map(\.name)
    #expect(names == ["mac-rex", "box"])
}

@Test func noCandidatesBeforeLogin() {
    // A peer without an owner reports 0 too: never matched against a self that is not logged in.
    let peers = [peer("mac-rex", user: 0), peer("box", user: 1)]
    #expect(Discovery.candidates(peers: peers, selfUserID: 0, existingHosts: []).isEmpty)
}

@Test func peersWithoutMagicDNSNameAreSkipped() {
    let bare = TailnetPeer(name: "box", dnsName: "", userID: 1, online: true)
    #expect(Discovery.candidates(peers: [bare], selfUserID: 1, existingHosts: []).isEmpty)
}

@Test func alreadyAddedPeersAreSkipped() {
    let addresses = [
        "wss://a-rex.tail0.ts.net",
        "wss://B-REX.Tail0.TS.net:443/",
        "wss://c-rex.tail0.ts.net./",
        "ws://d-rex.tail0.ts.net:7297/api",
        "wss://e-rex",  // MagicDNS short name
        "ws://100.64.0.6:7297",  // Tailscale IP
    ]
    let hosts = addresses.map { Host(name: "x", address: $0, route: .tailnet) }
    let peers = ["a-rex", "b-rex", "c-rex", "d-rex", "e-rex"].map { peer($0) }
        + [peer("f-rex", ips: ["100.64.0.6", "fd7a:115c:a1e0::6"]), peer("g-rex")]
    let names = Discovery.candidates(peers: peers, selfUserID: 1, existingHosts: hosts).map(\.name)
    #expect(names == ["g-rex"])
}

@Test func systemRouteHostsCountAsAddedToo() {
    let hosts = [Host(name: "Mac", address: "wss://mac-rex.tail0.ts.net", route: .system)]
    #expect(Discovery.candidates(peers: [peer("mac-rex")], selfUserID: 1, existingHosts: hosts).isEmpty)
}

@Test func candidatesSortRexNamesFirstThenByName() {
    let peers = [peer("zeta"), peer("Beta-Rex"), peer("alpha"), peer("mac-rex"), peer("Alpha-rex")]
    let names = Discovery.candidates(peers: peers, selfUserID: 1, existingHosts: []).map(\.name)
    #expect(names == ["Alpha-rex", "Beta-Rex", "mac-rex", "alpha", "zeta"])
}

@Test func dnsNameOfAddressVariants() {
    #expect(Discovery.dnsName(ofAddress: "wss://a.b.ts.net") == "a.b.ts.net")
    #expect(Discovery.dnsName(ofAddress: "wss://a.b.ts.net:443") == "a.b.ts.net")
    #expect(Discovery.dnsName(ofAddress: "wss://a.b.ts.net/") == "a.b.ts.net")
    #expect(Discovery.dnsName(ofAddress: "wss://A.B.TS.NET.:443/x") == "a.b.ts.net")
    #expect(Discovery.dnsName(ofAddress: " ws://127.0.0.1:7297 ") == "127.0.0.1")
    #expect(Discovery.dnsName(ofAddress: "a.b.ts.net") == "a.b.ts.net")
    #expect(Discovery.dnsName(ofAddress: "") == nil)
}

@Test func newRexHostsDropIgnoredAddedAndNonRex() {
    let results = [
        DiscoveredHost(dnsName: "a-rex.tail0.ts.net", displayName: "A", result: .rex(serverName: nil)),
        DiscoveredHost(dnsName: "B-REX.tail0.ts.net.", displayName: "B", result: .rex(serverName: nil)),
        DiscoveredHost(dnsName: "c-rex.tail0.ts.net", displayName: "C", result: .rex(serverName: nil)),
        DiscoveredHost(dnsName: "d.tail0.ts.net", displayName: "d", result: .refused),
        DiscoveredHost(dnsName: "e.tail0.ts.net", displayName: "e", result: .noAnswer),
        DiscoveredHost(dnsName: "f-rex.tail0.ts.net", displayName: "F", result: .rex(serverName: "F")),
    ]
    let hosts = [
        Host(name: "C", address: "wss://c-rex.tail0.ts.net:443/", route: .tailnet),
        Host(name: "F", address: "wss://f-rex", route: .tailnet),
    ]
    let offered = Discovery.newRexHosts(results, ignored: ["b-rex.tail0.ts.net."], existingHosts: hosts)
    #expect(offered.map(\.dnsName) == ["a-rex.tail0.ts.net"])
    #expect(offered.first?.address == "wss://a-rex.tail0.ts.net")
}

@Test func discoveredHostNormalizesItsName() {
    let host = DiscoveredHost(dnsName: "Mac-Rex.Tail0.ts.net.", displayName: "Mac", result: .refused)
    #expect(host.dnsName == "mac-rex.tail0.ts.net")
    #expect(host.id == host.dnsName)
}

@Test func aHostAddedByTailscaleIPIsNeitherProbedNorOffered() {
    let hosts = [Host(name: "Mac", address: "ws://100.64.0.6:7297", route: .system)]
    let mac = peer("mac-rex", ips: ["100.64.0.6", "fd7a:115c:a1e0::6"])
    #expect(Discovery.candidates(peers: [mac], selfUserID: 1, existingHosts: hosts).isEmpty)
    let found = DiscoveredHost(
        dnsName: mac.dnsName, displayName: "mac", result: .rex(serverName: nil), ips: mac.ips)
    #expect(Discovery.newRexHosts([found], ignored: [], existingHosts: hosts).isEmpty)
    #expect(Discovery.isAdded(dnsName: mac.dnsName, ips: mac.ips, existingHosts: hosts))
    #expect(!Discovery.isAdded(dnsName: mac.dnsName, existingHosts: hosts))  // without its IPs
    let v6 = [Host(name: "Mac", address: "ws://[fd7a:115c:a1e0::6]:7297", route: .system)]
    #expect(Discovery.isAdded(dnsName: mac.dnsName, ips: mac.ips, existingHosts: v6))
}

@Test func displayNameDropsOneRexSuffix() {
    #expect(Discovery.displayName(shortName: "mac-mini-rex") == "mac-mini")
    #expect(Discovery.displayName(shortName: "Studio-REX") == "Studio")
    #expect(Discovery.displayName(shortName: "a-rex-rex") == "a-rex")
    #expect(Discovery.displayName(shortName: "-rex") == "-rex")
    #expect(Discovery.displayName(shortName: "rex") == "rex")
    #expect(Discovery.displayName(shortName: "nas") == "nas")
}

private func found(_ name: String, _ result: ProbeResult = .rex(serverName: nil)) -> DiscoveredHost {
    DiscoveredHost(dnsName: "\(name).tail0.ts.net", displayName: name, result: result)
}

@Test func searchResultsKeepUnprobedPreviousOnesWhileUnderWay() {
    let previous = [found("a"), found("b"), found("gone")]
    let order = ["b.tail0.ts.net", "a.tail0.ts.net", "c.tail0.ts.net"]
    let partial = ["b.tail0.ts.net": found("b", .noAnswer)]
    let underWay = Discovery.searchResults(
        previous: previous, previousAccount: 1, account: 1, found: partial, order: order, stage: .underWay)
    #expect(underWay == [found("b", .noAnswer), found("a"), found("gone")])
    let all = ["b.tail0.ts.net": found("b"), "a.tail0.ts.net": found("a"), "c.tail0.ts.net": found("c", .refused)]
    let finished = Discovery.searchResults(
        previous: previous, previousAccount: 1, account: 1, found: all, order: order, stage: .finished)
    #expect(finished == [found("b"), found("a"), found("c", .refused)])
}

@Test func anAbortedSearchKeepsThePreviousResults() {
    let previous = [found("a"), found("b")]
    // The node went away: what was probed meanwhile failed for that, not for the machines.
    let partial = ["a.tail0.ts.net": found("a", .noAnswer)]
    let aborted = Discovery.searchResults(
        previous: previous, previousAccount: 1, account: 1, found: partial, order: ["a.tail0.ts.net"],
        stage: .aborted)
    #expect(aborted == previous)
}

@Test func anotherAccountsResultsAreDropped() {
    let previous = [found("theirs")]
    let partial = ["mine.tail0.ts.net": found("mine")]
    let order = ["mine.tail0.ts.net", "other.tail0.ts.net"]
    let underWay = Discovery.searchResults(
        previous: previous, previousAccount: 1, account: 2, found: partial, order: order, stage: .underWay)
    #expect(underWay == [found("mine")])
    let finished = Discovery.searchResults(
        previous: previous, previousAccount: 1, account: 2, found: partial, order: order, stage: .finished)
    #expect(finished == [found("mine")])
}
