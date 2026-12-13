import AuthenticationServices
import Darwin
import Foundation
import Observation
import TailnetKit
import TrikeClient
import TrikeSession
import UIKit

/// The in-app Tailscale node: one `TailnetNode` behind a loopback SOCKS5 proxy that
/// only `.tailnet` hosts use. It owns the node's lifecycle (start, login, logout, close after the
/// grace period, start again on the next foreground), the foreground health check, the network
/// fingerprint, and the per-host pings that the host header and the diagnostics show.
///
/// Privacy: the login URL, the tailnet name, host addresses and the proxy password are never
/// logged; `Phase` and `TailnetState` descriptions hide them.
@MainActor
@Observable
final class TailnetService {
    enum Phase: Equatable, CustomStringConvertible {
        case off
        case starting
        /// The login URL is a secret: shown to the login session only, never logged.
        case needsLogin(URL)
        case running
        case failed(String)

        var description: String {
            switch self {
            case .off: "off"
            case .starting: "starting"
            case .needsLogin: "needsLogin(<redacted>)"
            case .running: "running"
            case .failed(let reason): "failed(\(reason))"
            }
        }

        /// For a log line: the phase alone (a failure's text can name machines).
        var logName: String {
            switch self {
            case .off: "off"
            case .starting: "starting"
            case .needsLogin: "needs login"
            case .running: "running"
            case .failed: "failed"
            }
        }
    }

    /// A host's latest disco ping.
    struct PingRecord: Equatable {
        let ping: TailnetPing
        let at: Date
    }

    static let enabledKey = "tailnet.enabled"
    static let nodeNameKey = "tailnet.nodeName"
    /// How long `endpoint(for:)` waits for the node to be running.
    static let readyWait: Duration = .seconds(10)
    /// How long after `signIn()` the login sheet may still open by itself.
    static let signInWait: TimeInterval = 60
    static let pingInterval: Duration = .seconds(60)
    /// Short: a disco ping either answers fast or the path is in trouble anyway.
    static let pingTimeout: Duration = .seconds(2)
    /// DNS labels are at most 63 characters.
    static let maxNodeName = 63

    /// The switch in Settings → Tailscale (persisted).
    private(set) var enabled: Bool
    /// The node's name in the tailnet (persisted). Applies on the next start.
    var nodeName: String {
        didSet { UserDefaults.standard.set(nodeName, forKey: Self.nodeNameKey) }
    }
    private(set) var state: TailnetState?
    private(set) var phase: Phase = .off {
        didSet {
            if phase.logName != oldValue.logName { TrikeLog.log("tailnet", "phase \(phase.logName)") }
        }
    }
    /// The latest ping per `.tailnet` host, by host ID.
    private(set) var lastPing: [UUID: PingRecord] = [:]
    /// Hosts being pinged now.
    private(set) var measuring: Set<UUID> = []
    /// The login sheet is up.
    private(set) var loggingIn = false
    /// A logout is under way.
    private(set) var loggingOut = false
    /// When `signIn()` turned the node on: the login sheet opens as soon as the node asks for a
    /// login, if that is within `signInWait` (later, it would pop up out of the blue).
    @ObservationIgnored private var signInRequested: Date?

    /// The node just reported running (after a start or a login).
    @ObservationIgnored var onRunning: (() -> Void)?
    /// The health check restarted the proxy or rebuilt the node (once per repair): connections
    /// made through the old one may be dead, and `.tailnet` hosts should check theirs now rather
    /// than wait for their keepalive. `healthy`: the proxy answers again (false after a rebuild,
    /// while the node starts again, or when the restart did not help).
    @ObservationIgnored var onRouteReset: ((_ healthy: Bool) -> Void)?
    /// The node is being closed (switched off, logged out, rebuilt, suspended).
    @ObservationIgnored var onStop: (() -> Void)?
    @ObservationIgnored private var node: TailnetNode?
    /// Bumped by every start and stop; work for an older node skips its remaining steps.
    @ObservationIgnored private var generation = 0
    /// `TailnetNode.start` under way; its value is the node (even if stopped meanwhile, so the stop
    /// can close it).
    @ObservationIgnored private var startTask: Task<TailnetNode?, Never>?
    /// The last stop's close. A new start waits for it: two nodes must never share the state dir.
    @ObservationIgnored private var closing: Task<Void, Never>?
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    /// The health check in flight: whether the node ended healthy, and whether it restarted the
    /// proxy on the way.
    @ObservationIgnored private var healthTask: Task<(healthy: Bool, restartedProxy: Bool), Never>?
    /// Some caller of the check in flight asked for a rebuild.
    @ObservationIgnored private var healthWantsRebuild = false
    @ObservationIgnored private var pingTask: Task<Void, Never>?
    @ObservationIgnored private var pingTargets: @MainActor () -> [(id: UUID, address: String)] = { [] }
    @ObservationIgnored private var authSession: ASWebAuthenticationSession?
    @ObservationIgnored private let loginAnchor = LoginAnchor()
    /// The network fingerprint last acted on (the first sample of a node, a rebind, or the network
    /// as the app left with the node running). Holds addresses: never log it.
    @ObservationIgnored private var lastFingerprint: String?
    /// Bumped by every `didEnterBackground`: a `didBecomeActive` that finishes after the app left
    /// again does not resume the pings.
    @ObservationIgnored private var backgroundEntries = 0

    init() {
        let defaults = UserDefaults.standard
        enabled = defaults.bool(forKey: Self.enabledKey)
        nodeName = defaults.string(forKey: Self.nodeNameKey) ?? Self.defaultNodeName
    }

    // MARK: lifecycle

    /// The switch: on starts the node (and asks for a login the first time), off closes it.
    func setEnabled(_ on: Bool) {
        guard on != enabled else { return }
        enabled = on
        UserDefaults.standard.set(on, forKey: Self.enabledKey)
        if on {
            let name = Self.label(nodeName)
            nodeName = name.isEmpty ? Self.defaultNodeName : name
            start()
            resumePinging()
        } else {
            stopPinging()
            stop()
        }
    }

    /// Starts the node if it is enabled and not running or starting already. State lives in
    /// `Application Support/tailnet`. Polls its state every second until it is running or needs a
    /// login, then every 30 s.
    func start() {
        guard enabled, node == nil, startTask == nil else { return }
        generation += 1
        let generation = generation
        phase = .starting
        state = nil
        let previousClose = closing
        let name = nodeName
        startTask = Task {
            await previousClose?.value
            do {
                let directory = try Self.stateDirectory()
                let node = try await TailnetNode.start(directory: directory, hostname: name, ephemeral: false)
                guard generation == self.generation else { return node }  // stopped meanwhile: it closes this
                self.node = node
                self.startTask = nil
                self.lastFingerprint = nil
                self.poll(node, generation)
                return node
            } catch {
                guard generation == self.generation else { return nil }
                self.startTask = nil
                self.signInRequested = nil
                self.phase = .failed(String(describing: error))
                return nil
            }
        }
    }

    /// Closes the node (the switch went off, a logout, a rebuild, or the end of the grace period).
    /// The close runs in the background; the next `start()` waits for it.
    func stop() {
        generation += 1
        signInRequested = nil
        onStop?()
        pollTask?.cancel()
        pollTask = nil
        authSession?.cancel()
        let starting = startTask
        let node = node
        startTask = nil
        self.node = nil
        state = nil
        phase = .off
        lastPing = [:]
        let previousClose = closing
        closing = Task {
            await previousClose?.value
            if let started = await starting?.value { await started.close() }
            await node?.close()
        }
    }

    /// A new node from the same saved login: close, then start once closed.
    private func restart() {
        stop()
        start()
    }

    /// The end of the grace period: the node closes (iOS would freeze its sockets anyway). Not
    /// while it waits for a login, which would void the login URL the user may have open.
    func suspend() async {
        stopPinging()
        guard node != nil || startTask != nil else { return }
        if case .needsLogin = phase { return }
        stop()
        await closing?.value
    }

    /// Back in the foreground (before the hosts reconnect): a node closed by `suspend()` starts
    /// again; a node kept through the grace period gets the health check (proxy, then the node)
    /// and a rebind if the network changed while away. Then the pings resume.
    func didBecomeActive(interfaces: Set<String>) async {
        guard enabled else { return }
        // Not if the app left again during the health check: `didEnterBackground` stopped the
        // pings, and they must stay stopped until the next foreground.
        let entries = backgroundEntries
        defer { if entries == backgroundEntries { resumePinging() } }
        guard node != nil || startTask != nil else {
            start()
            return
        }
        guard phase == .running else { return }
        await ensureHealthy(rebuild: true)
        networkMayHaveChanged(interfaces: interfaces)
    }

    /// Leaving: remember the network as it is, to compare when the app returns.
    func didEnterBackground(interfaces: Set<String>) {
        backgroundEntries += 1
        stopPinging()
        // Only a running node has acted on every change so far (path updates rebind it).
        guard node != nil, phase == .running else { return }
        lastFingerprint = Self.fingerprint(interfaces: interfaces)
    }

    private func poll(_ node: TailnetNode, _ generation: Int) {
        pollTask?.cancel()
        pollTask = Task {
            while !Task.isCancelled {
                let state = await node.state()
                guard !Task.isCancelled, generation == self.generation else { return }
                apply(state)
                let settled = (state?.running ?? false) || (state?.needsLogin ?? false)
                try? await Task.sleep(for: settled && !loggingIn ? .seconds(30) : .seconds(1))
            }
        }
    }

    /// Restarts the poll loop now (a login started or ended).
    private func pollNow() {
        guard let node else { return }
        poll(node, generation)
    }

    private func apply(_ state: TailnetState?) {
        if self.state != state { self.state = state }
        guard let state else { return }  // undecodable: keep the phase
        let phase: Phase
        if state.running {
            phase = .running
        } else if state.needsLogin, let url = URL(string: state.authURL ?? "") {
            phase = .needsLogin(url)
        } else {
            phase = .starting
        }
        if self.phase != phase {
            self.phase = phase
            if phase == .running { onRunning?() }
        }
        if let requested = signInRequested {
            let recent = Date().timeIntervalSince(requested) <= Self.signInWait
            if phase != .starting || !recent {
                signInRequested = nil
                if recent, case .needsLogin = phase { login() }
            }
        }
        // Logged in: the login sheet has done its job (it has no callback to finish on).
        if phase == .running, let authSession { authSession.cancel() }
    }

    // MARK: peers

    /// The logged-in user's Tailscale ID; 0 before login (or from an xcframework built before
    /// the field existed).
    var selfUserID: Int64 { state?.selfUserID ?? 0 }

    /// The node's peers, for Rex discovery. Names and addresses: never log them.
    var peers: [TailnetPeer] {
        (state?.peers ?? []).map { peer in
            TailnetPeer(name: peer.name, dnsName: peer.dnsName, userID: peer.userID ?? 0, online: peer.online, ips: peer.ips)
        }
    }

    // MARK: login

    /// Log In (Settings → Tailscale, the onboarding): turns the node on if it is off (or starts it
    /// if it is not running), then opens the login sheet once the node asks for a login. Nothing
    /// to do when it is logged in already.
    func signIn() {
        if case .needsLogin = phase {
            login()
            return
        }
        guard phase != .running else { return }
        if !enabled {
            setEnabled(true)
        } else if case .failed = phase {
            restart()
        } else {
            start()
        }
        // After the start: a restart's stop clears it.
        signInRequested = Date()
    }

    /// The sign-in is no longer wanted (the user left the screen that asked for it): the login
    /// sheet does not open by itself.
    func cancelSignIn() {
        signInRequested = nil
    }

    /// Opens the login URL in a web authentication sheet. It has no callback URL: the sheet is
    /// dismissed once the node reports running (or the user closes it).
    func login() {
        guard case .needsLogin(let url) = phase, authSession == nil else { return }
        let session = ASWebAuthenticationSession(url: url, callbackURLScheme: nil) { [weak self] _, _ in
            Task { @MainActor in self?.loginEnded() }
        }
        session.presentationContextProvider = loginAnchor
        authSession = session
        loggingIn = true
        if !session.start() {
            loginEnded()
            return
        }
        pollNow()
    }

    private func loginEnded() {
        authSession = nil
        loggingIn = false
        pollNow()
    }

    /// Logs the node out of the tailnet, then starts a fresh one, which asks for a login again.
    func logout() async {
        guard let node, !loggingOut else { return }
        let generation = generation
        loggingOut = true
        defer { loggingOut = false }
        do {
            try await node.logout()
        } catch {
            guard generation == self.generation else { return }
            phase = .failed(String(describing: error))
            return
        }
        guard generation == self.generation else { return }  // switched off or rebuilt meanwhile
        restart()
    }

    // MARK: routing

    /// The endpoint for a `.tailnet` host: `address` through the node's SOCKS5 proxy. Waits up to
    /// `readyWait` for the node to be running, checks its health (restarting the proxy if needed),
    /// and throws `TailnetUnavailable` otherwise.
    func endpoint(for address: String) async throws -> ServerEndpoint {
        let base = try ServerEndpoint(address)
        let clock = ContinuousClock()
        let deadline = clock.now + Self.readyWait
        while true {
            guard enabled else { throw TailnetUnavailable(reason: .off) }
            if phase == .running, let node {
                guard await ensureHealthy(rebuild: false), let proxy = await node.proxy() else {
                    throw TailnetUnavailable(reason: .unhealthy)
                }
                return base.with(proxy: proxy)
            }
            if case .needsLogin = phase { throw TailnetUnavailable(reason: .needsLogin) }
            if case .failed(let reason) = phase { throw TailnetUnavailable(reason: .failed(reason)) }
            if clock.now >= deadline { throw TailnetUnavailable(reason: .notConnected) }
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    /// The node is running and its proxy accepts connections; if not, the proxy restarts (a new
    /// port and credentials; iOS may have taken the listener, tailscale/tailscale#20060). With
    /// `rebuild`, a node still unhealthy after that is closed and started again (#21353). Either
    /// repair calls `onRouteReset`, once. Checks in flight are shared (the first caller to resume
    /// acts for all of them, rebuilding if any asked to); a check that outlived its node (stopped
    /// or rebuilt meanwhile) reports unhealthy and repairs nothing.
    @discardableResult
    func ensureHealthy(rebuild: Bool) async -> Bool {
        let generation = generation
        let task: Task<(healthy: Bool, restartedProxy: Bool), Never>
        if let healthTask {
            task = healthTask
            if rebuild { healthWantsRebuild = true }
        } else {
            guard let node, phase == .running else { return false }
            task = Task {
                if await node.healthy() { return (true, false) }
                try? await node.restartProxy()
                return (await node.healthy(), true)
            }
            healthTask = task
            healthWantsRebuild = rebuild
        }
        let result = await task.value
        // The first caller to resume acts on the check; the others only read its result.
        let first = healthTask == task
        let wantsRebuild = first && healthWantsRebuild
        if first {
            healthTask = nil
            healthWantsRebuild = false
        }
        guard generation == self.generation else { return false }
        guard first else { return result.healthy }
        if !result.healthy, wantsRebuild, phase == .running {
            TrikeLog.log("tailnet", "health check failed: rebuilding the node")
            restart()
            onRouteReset?(false)
        } else if result.restartedProxy {
            TrikeLog.log("tailnet", "health check: proxy restarted (\(result.healthy ? "healthy" : "still unhealthy"))")
            onRouteReset?(result.healthy)
        }
        return result.healthy
    }

    // MARK: network

    /// The system path changed (debounced, in the foreground): rebind only if the interfaces or
    /// their addresses really differ from the last fingerprint acted on, since a needless rebind
    /// can drop a direct path to DERP for a while.
    func networkMayHaveChanged(interfaces: Set<String>) {
        guard let node, phase == .running else { return }
        let fingerprint = Self.fingerprint(interfaces: interfaces)
        guard fingerprint != lastFingerprint else { return }
        let first = lastFingerprint == nil
        lastFingerprint = fingerprint  // the node's first sample, or the rebind below
        guard !first else { return }
        TrikeLog.log("tailnet", "network changed: rebinding the node")
        Task { await node.networkChanged() }
    }

    /// The path's interfaces ("name type", from `NWPathMonitor`) plus every running non-loopback
    /// interface's addresses, sorted: IPv4 in full, IPv6 as its /64 prefix (temporary addresses
    /// rotate within the prefix without the route changing). Link-local addresses and the AWDL
    /// interfaces churn on their own, so they are left out.
    nonisolated static func fingerprint(interfaces: Set<String>) -> String {
        var entries = interfaces
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return entries.sorted().joined(separator: "|") }
        defer { freeifaddrs(list) }
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(truncatingIfNeeded: entry.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0,
                let address = entry.pointee.ifa_addr
            else { continue }
            let name = String(cString: entry.pointee.ifa_name)
            if name.hasPrefix("awdl") || name.hasPrefix("llw") { continue }
            switch Int32(address.pointee.sa_family) {
            case AF_INET:
                let bytes = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    withUnsafeBytes(of: $0.pointee.sin_addr) { Array($0) }
                }
                if bytes[0] == 169 && bytes[1] == 254 { continue }  // link-local
                entries.insert("\(name) \(bytes.map(String.init).joined(separator: "."))")
            case AF_INET6:
                let bytes = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                    withUnsafeBytes(of: $0.pointee.sin6_addr) { Array($0) }
                }
                if bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80 { continue }  // fe80::/10 link-local
                let prefix = bytes.prefix(8).map { String(format: "%02x", $0) }.joined()
                entries.insert("\(name) \(prefix)/64")
            default:
                continue
            }
        }
        return entries.sorted().joined(separator: "|")
    }

    // MARK: pings

    /// Pings every target every `pingInterval` while the app is in the foreground (from when the
    /// node is running). `targets` gives the `.tailnet` hosts.
    func startPinging(_ targets: @escaping @MainActor () -> [(id: UUID, address: String)]) {
        pingTargets = targets
        resumePinging()
    }

    private func resumePinging() {
        pingTask?.cancel()
        guard enabled else {
            pingTask = nil
            return
        }
        pingTask = Task {
            while !Task.isCancelled {
                guard phase == .running else {
                    try? await Task.sleep(for: .seconds(2))
                    continue
                }
                await measureAll()
                try? await Task.sleep(for: Self.pingInterval)
            }
        }
    }

    private func stopPinging() {
        pingTask?.cancel()
        pingTask = nil
    }

    /// Pings every `.tailnet` host now ("Measure Again").
    func measureAll() async {
        for target in pingTargets() {
            guard !Task.isCancelled else { return }
            await measure(target.id, address: target.address)
        }
    }

    /// One disco ping to a host's node (the address's host name: a MagicDNS name or an IP).
    func measure(_ hostID: UUID, address: String) async {
        // Not during a health check: a proxy restart or rebuild may be under way.
        guard let node, phase == .running, healthTask == nil, !measuring.contains(hostID) else { return }
        let generation = generation
        let target = URL(string: address)?.host ?? address
        measuring.insert(hostID)
        defer { measuring.remove(hostID) }
        let ping = await node.ping(target, timeout: Self.pingTimeout)
        guard generation == self.generation else { return }  // a ping of a node that is gone
        lastPing[hostID] = PingRecord(ping: ping, at: .now)
    }

    // MARK: text

    /// "Direct 12 ms", "Peer relay 40 ms", "DERP (tok) 180 ms"; nil for a failed ping.
    static func pathText(_ ping: TailnetPing) -> String? {
        guard ping.ok else { return nil }
        let ms = Int((ping.latencyMs ?? 0).rounded())
        guard ping.path != nil else { return String(localized: "\(ms) ms") }
        return String(localized: "\(PathKind.text(ping)) \(ms) ms")
    }

    /// "Off", "Starting…", "Needs login", "Connected", "Failed".
    var phaseText: String {
        switch phase {
        case .off: String(localized: "Off")
        case .starting: String(localized: "Starting…")
        case .needsLogin: String(localized: "Needs login")
        case .running: String(localized: "Connected")
        case .failed: String(localized: "Failed")
        }
    }

    // MARK: helpers

    /// `Application Support/tailnet`, created on first use and kept out of backups (the node's
    /// keys must not be restored onto another device).
    private static func stateDirectory() throws -> URL {
        var directory = URL.applicationSupportDirectory.appending(path: "tailnet", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? directory.setResourceValues(values)
        return directory
    }

    /// "trike-" + the device's name as a DNS label ("trike-iphone": iOS reports the model, not
    /// the user's device name, without a special entitlement).
    static var defaultNodeName: String {
        let device = label(UIDevice.current.name)
        return label("trike-" + (device.isEmpty ? "ios" : device))
    }

    /// `name` as a DNS label: lowercase ASCII letters and digits, other runs as one hyphen, no
    /// hyphen at either end, at most `maxNodeName` characters; empty if nothing is left.
    static func label(_ name: String) -> String {
        var label = ""
        for scalar in name.lowercased().unicodeScalars {
            if scalar.isASCII, CharacterSet.alphanumerics.contains(scalar) {
                label.unicodeScalars.append(scalar)
            } else if !label.isEmpty, !label.hasSuffix("-") {
                label.append("-")
            }
        }
        label = String(label.prefix(maxNodeName))
        while label.hasSuffix("-") { label.removeLast() }
        return label
    }
}

/// Why a `.tailnet` host has no endpoint.
struct TailnetUnavailable: Error, LocalizedError, CustomStringConvertible, LogDescribable {
    /// The reason's kind only (a failure's text can name machines).
    var logDescription: String {
        switch reason {
        case .off: "tailnet off"
        case .needsLogin: "tailnet needs login"
        case .notConnected: "tailnet not connected"
        case .unhealthy: "tailnet unhealthy"
        case .failed: "tailnet failed"
        }
    }

    enum Reason {
        case off, needsLogin, notConnected, unhealthy
        case failed(String)
    }

    let reason: Reason

    var description: String {
        switch reason {
        case .off: String(localized: "Built-in Tailscale is off")
        case .needsLogin: String(localized: "Built-in Tailscale needs a login")
        case .notConnected: String(localized: "Built-in Tailscale is not connected")
        case .unhealthy: String(localized: "Built-in Tailscale is not responding")
        case .failed(let detail): String(localized: "Built-in Tailscale failed: \(detail)")
        }
    }

    var errorDescription: String? { description }
}

/// The window the login sheet presents over.
private final class LoginAnchor: NSObject, ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let windows = scenes.flatMap(\.windows)
            return windows.first(where: \.isKeyWindow) ?? windows.first ?? ASPresentationAnchor()
        }
    }
}
