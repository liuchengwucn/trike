import Foundation
import Observation
import TrikeClient
import TrikeSession

/// Rex discovery: probes the user's own online machines on the built-in tailnet for
/// a Rex server at `wss://<MagicDNS name>/api/control`, and offers the ones not added yet (the
/// home banner, Settings → Hosts → Search for Rex Servers).
///
/// Only while the built-in node runs and is logged in: through the system Tailscale VPN the app
/// cannot see the tailnet's devices. Privacy: log lines carry counts only, never a machine's name
/// or address.
@MainActor
@Observable
final class DiscoveryModel {
    /// At most this many probes at once.
    static let maxConcurrentProbes = 8
    /// A search triggered by the node coming up or the app coming back runs at most this often.
    static let minimumInterval: TimeInterval = 10 * 60
    /// Pull to refresh on the home searches again at most this often.
    static let refreshInterval: TimeInterval = 60

    /// Every machine probed by the latest search, in candidate order (Rex servers named by the
    /// server, the others by `Discovery.displayName(shortName:)`). Updated as each probe ends; a
    /// machine the next search no longer finds goes when that search ends
    /// (`Discovery.searchResults`).
    private(set) var results: [DiscoveredHost] = []
    private(set) var isSearching = false
    /// When the latest search finished (an aborted one does not count).
    private(set) var lastSearch: Date?
    /// Normalized MagicDNS names the user chose not to be offered again (`Discovery.ignoredKey`).
    private(set) var ignored: Set<String>

    /// The Tailscale user `results` belong to: shown only while that user is signed in.
    @ObservationIgnored private var resultsUserID: Int64 = 0
    /// The Tailscale user the last finished search ran as: another account searches at once.
    @ObservationIgnored private var lastUserID: Int64 = 0
    /// The search under way, its user, and its number (a newer search or a cancel bumps it, and
    /// the older run then leaves the state alone).
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var searchUserID: Int64 = 0
    @ObservationIgnored private var searchGeneration = 0
    /// The results (and their user) from before the search under way, for a cancel to restore.
    @ObservationIgnored private var searchPrevious: ([DiscoveredHost], Int64) = ([], 0)
    /// A search asked for while one ran (same user): it runs when that one ends.
    @ObservationIgnored private var pendingReason: String?
    /// A search was cut off before it finished (the node stopped or was rebuilt, the proxy
    /// restarted): the next `searchIfStaleOrInterrupted` runs one whatever the interval.
    @ObservationIgnored private var interrupted = false
    /// Searches `searchIfStaleOrInterrupted` ran for an interruption since a search last finished:
    /// at most `maxInterruptedReruns`, so a node or proxy that keeps failing cannot loop.
    @ObservationIgnored private var interruptedReruns = 0
    static let maxInterruptedReruns = 1
    /// The search (by generation) waiting for the node's proxy (`TailnetService.endpoint`), whose
    /// health check may restart the proxy itself.
    @ObservationIgnored private var resolvingGeneration: Int?

    @ObservationIgnored private let tailnet: TailnetService
    /// The saved hosts (set by `AppModel`): what is added already.
    @ObservationIgnored var hosts: @MainActor () -> [Host] = { [] }
    /// Adds a host the way the host settings do (set by `AppModel`).
    @ObservationIgnored var addHost: @MainActor (Host) -> Void = { _ in }
    /// DEBUG launch (`TRIKE_DEBUG_DISCOVERY`): fixed results, and no real search.
    @ObservationIgnored private var faked = false

    init(tailnet: TailnetService) {
        self.tailnet = tailnet
        ignored = Set((UserDefaults.standard.stringArray(forKey: Discovery.ignoredKey) ?? []).map(Discovery.normalized))
    }

    /// The results to show: none unless the node can search as the user they were found for.
    var visibleResults: [DiscoveredHost] {
        if faked { return results }
        guard canSearch, resultsUserID == tailnet.selfUserID else { return [] }
        return results
    }

    /// The Rex servers to offer on the home: neither ignored nor added already.
    var newRexHosts: [DiscoveredHost] {
        Discovery.newRexHosts(visibleResults, ignored: ignored, existingHosts: hosts())
    }

    /// The Rex servers that are not added yet, ignored ones included (the sheet's checklist).
    var addableRexHosts: [DiscoveredHost] {
        Discovery.newRexHosts(visibleResults, ignored: [], existingHosts: hosts())
    }

    /// The built-in node can search now: on, running, logged in.
    var canSearch: Bool {
        tailnet.enabled && tailnet.phase == .running && tailnet.selfUserID != 0
    }

    func isIgnored(_ host: DiscoveredHost) -> Bool { ignored.contains(host.dnsName) }

    func isAdded(_ host: DiscoveredHost) -> Bool {
        Discovery.isAdded(dnsName: host.dnsName, ips: host.ips, existingHosts: hosts())
    }

    /// A search, unless one finished within `interval` as the same Tailscale user, or one as that
    /// user is under way (the node came up, the app came back: `minimumInterval`; pull to refresh:
    /// `refreshInterval`). A new account searches at once.
    func searchIfStale(reason: String, interval: TimeInterval = DiscoveryModel.minimumInterval) {
        let user = tailnet.selfUserID
        if isSearching, searchUserID == user { return }
        let sameUser = user == lastUserID
        if sameUser, let lastSearch, Date().timeIntervalSince(lastSearch) < interval { return }
        search(reason: sameUser ? reason : "\(reason), another account")
    }

    /// The search under way is still getting the node's proxy: a proxy restart now is its own
    /// health check's, and it goes on with the new proxy.
    var isResolvingProxy: Bool {
        isSearching && resolvingGeneration == searchGeneration
    }

    /// `searchIfStale`, or a search at once if the last one was cut off (`cancelSearch`, an
    /// aborted search), so a search interrupted by a node or proxy restart runs again on the new
    /// one: at most `maxInterruptedReruns` times until a search finishes.
    func searchIfStaleOrInterrupted(reason: String) {
        if interrupted, interruptedReruns < Self.maxInterruptedReruns, canSearch, !faked {
            interruptedReruns += 1
            search(reason: "\(reason), after an interrupted search")
        } else {
            searchIfStale(reason: reason)
        }
    }

    /// Probes every candidate (`Discovery.candidates`), at most `maxConcurrentProbes` at once,
    /// each within `RexProbe.defaultTimeout`. Nothing while the node is off, not running or not
    /// logged in. While a search runs as the same user, this one runs after it; a search as
    /// another user is cancelled for this one.
    func search(reason: String) {
        guard !faked, canSearch else { return }
        let userID = tailnet.selfUserID
        if isSearching {
            guard searchUserID != userID else {
                pendingReason = reason
                return
            }
            cancelSearch()
        }
        let candidates = Discovery.candidates(peers: tailnet.peers, selfUserID: userID, existingHosts: hosts())
        interrupted = false
        searchGeneration += 1
        searchUserID = userID
        isSearching = true
        TrikeLog.log("discovery", "searching (\(reason)): \(candidates.count) candidates")
        let generation = searchGeneration
        let previous = (results, resultsUserID)
        searchPrevious = previous
        searchTask = Task {
            await run(candidates, userID: userID, generation: generation, previous: previous)
        }
    }

    /// Stops the search under way (the node stops, the account changes, the proxy restarts): the
    /// results go back to what they were before it, and it counts as interrupted
    /// (`searchIfStaleOrInterrupted`). Whether there was one to stop.
    @discardableResult
    func cancelSearch() -> Bool {
        pendingReason = nil
        guard isSearching else { return false }
        interrupted = true
        searchTask?.cancel()
        searchTask = nil
        searchGeneration += 1
        isSearching = false
        (results, resultsUserID) = searchPrevious
        TrikeLog.log("discovery", "search cancelled")
        return true
    }

    /// The search is still the current one, and the node still runs as its user.
    private func stillValid(_ generation: Int, _ userID: Int64) -> Bool {
        generation == searchGeneration && !Task.isCancelled && canSearch && tailnet.selfUserID == userID
    }

    private func run(
        _ candidates: [TailnetPeer], userID: Int64, generation: Int, previous: ([DiscoveredHost], Int64)
    ) async {
        let order = candidates.map { Discovery.normalized($0.dnsName) }
        var found: [String: DiscoveredHost] = [:]
        var complete = true
        func show(_ stage: Discovery.SearchStage) {
            results = Discovery.searchResults(
                previous: previous.0, previousAccount: previous.1, account: userID, found: found, order: order,
                stage: stage)
            resultsUserID = stage == .aborted ? previous.1 : userID
        }
        // The node's proxy, once for the whole search (each `endpoint(for:)` may wait for the node
        // and check its health): every probe then gets its own 8 s.
        var proxy: ProxySettings?
        if let first = order.first {
            resolvingGeneration = generation
            proxy = try? await tailnet.endpoint(for: "wss://\(first)").proxy
            if resolvingGeneration == generation { resolvingGeneration = nil }
            complete = proxy != nil
        }
        if complete, stillValid(generation, userID), let proxy {
            let version = AppModel.appVersion
            await withTaskGroup(of: DiscoveredHost.self) { group in
                var next = 0
                while next < min(candidates.count, Self.maxConcurrentProbes) {
                    let peer = candidates[next]
                    group.addTask { await Self.probe(peer, proxy: proxy, version: version) }
                    next += 1
                }
                for await host in group {
                    guard stillValid(generation, userID) else {
                        complete = false
                        group.cancelAll()
                        break
                    }
                    found[host.dnsName] = host
                    show(.underWay)
                    if next < candidates.count {
                        let peer = candidates[next]
                        group.addTask { await Self.probe(peer, proxy: proxy, version: version) }
                        next += 1
                    }
                }
            }
        }
        // A newer search or a cancel owns the state now.
        guard generation == searchGeneration else { return }
        searchTask = nil
        isSearching = false
        if complete, stillValid(generation, userID) {
            show(.finished)
            interruptedReruns = 0
            lastSearch = Date()
            lastUserID = userID
            let rex = found.values.filter { if case .rex = $0.result { true } else { false } }.count
            let refused = found.values.filter { $0.result == .refused }.count
            TrikeLog.log(
                "discovery", "done: \(rex) Rex, \(refused) refused, \(found.count - rex - refused) no answer")
        } else {
            // The node went away or changed accounts: the probes failed for that, not for the
            // machines. Not counted as a search, and run again once the node is back.
            show(.aborted)
            interrupted = true
            TrikeLog.log("discovery", "search stopped: the node is gone or another account signed in")
        }
        if let reason = pendingReason {
            pendingReason = nil
            search(reason: reason)
        }
    }

    /// One machine through the node's proxy; an address that does not parse is `.noAnswer`.
    nonisolated private static func probe(_ peer: TailnetPeer, proxy: ProxySettings, version: String) async
        -> DiscoveredHost
    {
        let dnsName = Discovery.normalized(peer.dnsName)
        let result: ProbeResult
        if let endpoint = try? ServerEndpoint("wss://\(dnsName)").with(proxy: proxy) {
            result = await RexProbe.probe(endpoint: endpoint, timeout: RexProbe.defaultTimeout, version: version)
        } else {
            result = .noAnswer
        }
        let name: String
        if case .rex(let serverName?) = result, !serverName.isEmpty {
            name = serverName
        } else {
            name = Discovery.displayName(shortName: peer.name.isEmpty ? String(dnsName.prefix { $0 != "." }) : peer.name)
        }
        return DiscoveredHost(dnsName: dnsName, displayName: name, result: result, ips: peer.ips)
    }

    // MARK: actions

    /// Adds the server as a host (built-in Tailscale, kept connected), named by the server. It
    /// leaves the ignore list if it was on it.
    func add(_ host: DiscoveredHost) {
        guard case .rex = host.result, !isAdded(host) else { return }
        if ignored.remove(host.dnsName) != nil { saveIgnored() }
        addHost(Host(name: host.displayName, address: host.address, route: .tailnet, monitored: true))
        TrikeLog.log("discovery", "added a host")
    }

    /// The sheet's Add: the checked servers are added, the unchecked ones ignored.
    func add(_ checked: [DiscoveredHost], ignoring unchecked: [DiscoveredHost]) {
        for host in checked { add(host) }
        for host in unchecked { ignore(host) }
    }

    /// Not offered again (kept by MagicDNS name).
    func ignore(_ host: DiscoveredHost) {
        guard ignored.insert(host.dnsName).inserted else { return }
        saveIgnored()
    }

    private func saveIgnored() {
        UserDefaults.standard.set(ignored.sorted(), forKey: Discovery.ignoredKey)
    }

    #if DEBUG
        /// `TRIKE_DEBUG_DISCOVERY=one|many|none|searching`: fixed results for screenshots (example
        /// names only).
        func fake(_ kind: String) {
            faked = true
            let mini = DiscoveredHost(
                dnsName: "mac-mini-rex.example.ts.net", displayName: "mac-mini", result: .rex(serverName: nil))
            switch kind {
            case "one":
                results = [mini]
            case "searching":
                results = [mini]
                isSearching = true
                return  // not finished
            case "none":
                results = [
                    DiscoveredHost(dnsName: "macbook-air.example.ts.net", displayName: "macbook-air", result: .noAnswer),
                    DiscoveredHost(dnsName: "nas.example.ts.net", displayName: "nas", result: .noAnswer),
                ]
            default:
                results = [
                    mini,
                    DiscoveredHost(
                        dnsName: "studio-rex.example.ts.net", displayName: "studio", result: .rex(serverName: nil)),
                    DiscoveredHost(dnsName: "work-mac-rex.example.ts.net", displayName: "work-mac", result: .refused),
                    DiscoveredHost(dnsName: "nas.example.ts.net", displayName: "nas", result: .noAnswer),
                ]
            }
            lastSearch = Date()
        }
    #endif
}
