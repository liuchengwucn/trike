import Foundation
import TrikeClient

/// A peer of the in-app tailnet node, as discovery needs it (from `TailnetState.peers`).
/// `dnsName` and `ips` are addresses: never log them.
public struct TailnetPeer: Sendable, Equatable, Hashable {
    /// The MagicDNS short name ("mac-mini-rex").
    public var name: String
    /// The full MagicDNS name without the trailing dot ("mac-mini-rex.tail1234.ts.net").
    public var dnsName: String
    /// The Tailscale user that owns the node.
    public var userID: Int64
    public var online: Bool
    /// The node's Tailscale IPs.
    public var ips: [String]

    public init(name: String, dnsName: String, userID: Int64, online: Bool, ips: [String] = []) {
        self.name = name
        self.dnsName = dnsName
        self.userID = userID
        self.online = online
        self.ips = ips
    }
}

/// One probed machine: what answered at `wss://<dnsName>/api/control`.
public struct DiscoveredHost: Sendable, Equatable, Identifiable {
    /// The MagicDNS name, lowercased, without the trailing dot. Never log it.
    public var dnsName: String
    /// The server's name, else `Discovery.displayName(shortName:)` of the MagicDNS short name.
    public var displayName: String
    public var result: ProbeResult
    /// The machine's Tailscale IPs (to tell a host added by IP). Addresses: never log them.
    public var ips: [String]

    public var id: String { dnsName }

    public init(dnsName: String, displayName: String, result: ProbeResult, ips: [String] = []) {
        self.dnsName = Discovery.normalized(dnsName)
        self.displayName = displayName
        self.result = result
        self.ips = ips
    }

    /// The address a host added from this result gets.
    public var address: String { "wss://\(dnsName)" }
}

/// Finding Rex servers on the user's own tailnet: which peers to probe, and which
/// results to offer. Pure; the app runs the probes (`RexProbe`) and keeps the ignore list.
public enum Discovery {
    /// `UserDefaults` key of the ignore list: an array of normalized MagicDNS names.
    public static let ignoredKey = "discovery.ignored.v1"

    /// Online peers of the same user whose MagicDNS name is not already a host's address host.
    /// Sorted: names ending in "-rex" first, then by name.
    ///
    /// Rex admits only its owner by default, so other users' machines are not probed. Before
    /// login (`selfUserID == 0`) there are no candidates. A host counts as added if its address
    /// host is the peer's MagicDNS name, its short name (an address without dots), or one of its
    /// Tailscale IPs, whatever the route, port or path.
    public static func candidates(peers: [TailnetPeer], selfUserID: Int64, existingHosts: [Host]) -> [TailnetPeer] {
        guard selfUserID != 0 else { return [] }
        let added = addressHosts(existingHosts)
        return
            peers
            .filter { peer in
                guard peer.online, peer.userID == selfUserID, !normalized(peer.dnsName).isEmpty else { return false }
                return !isAdded(dnsName: peer.dnsName, shortName: peer.name, ips: peer.ips, addressHosts: added)
            }
            .sorted(by: isOrderedBefore)
    }

    /// Whether a machine is a host already: some host's address host is its MagicDNS name, its
    /// short name (an address without dots), or one of its Tailscale IPs, whatever the route,
    /// port or path. The one "already added" rule of discovery.
    public static func isAdded(dnsName: String, shortName: String? = nil, ips: [String] = [], existingHosts: [Host])
        -> Bool
    {
        isAdded(dnsName: dnsName, shortName: shortName, ips: ips, addressHosts: addressHosts(existingHosts))
    }

    /// The name to show for a machine without a server name: its MagicDNS short name with one
    /// trailing "-rex" removed when something is left ("mac-mini-rex" → "mac-mini").
    public static func displayName(shortName: String) -> String {
        let name = shortName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.lowercased().hasSuffix("-rex"), name.count > 4 else { return name }
        return String(name.dropLast(4))
    }

    /// The MagicDNS name a host address points at ("wss://a.b.ts.net[:443][/]" → "a.b.ts.net"),
    /// lowercased, without a trailing dot. nil if the address has no host.
    public static func dnsName(ofAddress address: String) -> String? {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = URL(string: trimmed).flatMap { $0.host == nil ? nil : $0 } ?? URL(string: "wss://" + trimmed)
        guard var host = url?.host, !host.isEmpty else { return nil }
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        let name = normalized(host)
        return name.isEmpty ? nil : name
    }

    /// A MagicDNS name as discovery compares it: lowercased, without a trailing dot.
    public static func normalized(_ dnsName: String) -> String {
        var name = dnsName.lowercased()
        while name.hasSuffix(".") { name.removeLast() }
        return name
    }

    /// The results to offer: Rex servers that are neither ignored nor already added, in order.
    public static func newRexHosts(_ results: [DiscoveredHost], ignored: Set<String>, existingHosts: [Host])
        -> [DiscoveredHost]
    {
        let added = addressHosts(existingHosts)
        let ignored = Set(ignored.map(normalized))
        return results.filter { result in
            guard case .rex = result.result, !ignored.contains(normalized(result.dnsName)) else { return false }
            return !isAdded(dnsName: result.dnsName, shortName: nil, ips: result.ips, addressHosts: added)
        }
    }

    /// Where a search stands, for `searchResults`.
    public enum SearchStage: Sendable {
        /// Probes are still running.
        case underWay
        /// Every candidate was probed.
        case finished
        /// Stopped before the end (the node went away, the account changed, cancelled).
        case aborted
    }

    /// The results to show for a search by `account` that has `found` so far (by normalized
    /// MagicDNS name) among `order` (the candidates' MagicDNS names, in order), given the
    /// results before it began (`previous`, found as `previousAccount`):
    /// - under way: this search's results in candidate order, then the previous ones for machines
    ///   not probed yet (so the banner does not flicker);
    /// - finished: this search's results only;
    /// - aborted: the previous results, as if the search had not run.
    /// Another account's previous results are never kept (they are not this account's machines),
    /// except that an aborted search restores them as they were.
    public static func searchResults(
        previous: [DiscoveredHost], previousAccount: Int64, account: Int64, found: [String: DiscoveredHost],
        order: [String], stage: SearchStage
    ) -> [DiscoveredHost] {
        let fresh = order.compactMap { found[normalized($0)] }
        switch stage {
        case .aborted:
            return previous
        case .finished:
            return fresh
        case .underWay:
            guard previousAccount == account else { return fresh }
            return fresh + previous.filter { found[$0.dnsName] == nil }
        }
    }

    /// The hosts' address hosts, normalized.
    private static func addressHosts(_ hosts: [Host]) -> Set<String> {
        Set(hosts.compactMap { dnsName(ofAddress: $0.address) })
    }

    private static func isAdded(dnsName: String, shortName: String?, ips: [String], addressHosts: Set<String>)
        -> Bool
    {
        let dns = normalized(dnsName)
        if addressHosts.contains(dns) { return true }
        let short = String(dns.prefix { $0 != "." })
        if !short.isEmpty, addressHosts.contains(short) { return true }
        if let shortName = shortName?.lowercased(), !shortName.isEmpty, addressHosts.contains(shortName) { return true }
        return ips.contains { addressHosts.contains($0.lowercased()) }
    }

    private static func isOrderedBefore(_ a: TailnetPeer, _ b: TailnetPeer) -> Bool {
        let aRex = a.name.lowercased().hasSuffix("-rex")
        let bRex = b.name.lowercased().hasSuffix("-rex")
        if aRex != bRex { return aRex }
        switch a.name.localizedCaseInsensitiveCompare(b.name) {
        case .orderedAscending: return true
        case .orderedDescending: return false
        case .orderedSame: return normalized(a.dnsName) < normalized(b.dnsName)
        }
    }
}
