import Foundation
import Network
import Observation
import TrikeClient
import TrikeProtocol
import TrikeSession
import UIKit

/// App-wide state: the hosts (one `HostModel` each), the selection, toasts and the banner, the
/// open terminal page's `WindowSession`, and background/foreground handling for all of them.
@MainActor
@Observable
final class AppModel {
    static let keepScreenOnKey = "keepScreenOnInTerminal"
    /// The collapsed session sections, as a JSON array of `"\(hostID)/\(sessionID)"` keys (older
    /// versions kept bare session IDs; those are read as the first saved host's).
    static let collapsedSessionsKey = "collapsedSessionIDs"
    /// The hosts whose sessions are folded away in the list, as a JSON array of host UUIDs.
    static let collapsedHostsKey = "collapsedHostIDs"
    /// The latest block colors seen on a stream (`rememberTheme`), as a JSON-encoded `RexTheme`.
    static let preferredThemeKey = "preferredRexTheme"
    /// The unread marks (`unread`), as a JSON-encoded `UnreadLedger`.
    static let unreadKey = "unread.v1"
    /// How long changes to the unread marks wait before they are saved (they come in bursts).
    static let unreadSaveDelay: Duration = .seconds(1)
    /// When each host's lists first loaded on this install (`firstSynced`), as a JSON object of
    /// host UUID → date.
    static let firstSyncedKey = "unread.firstSynced.v1"
    /// The open window (`selection`), as a JSON-encoded `Selection`: reopened at the next cold
    /// launch (`startRestore`). Removed when the user goes back to the list.
    static let lastSelectionKey = "lastSelection.v1"
    /// How long the restore waits for the host's lists to load at launch, at most: later, a jump
    /// into a terminal would surprise.
    static let restoreLoadWait: Duration = .seconds(8)
    /// How long after the lists loaded the window may take to be listed.
    static let restoreWait: Duration = .seconds(5)
    /// How long the connections stay up after the app goes to the background, at
    /// most: the teardown must finish while iOS still lets the app run (see `graceWait()`).
    static let gracePeriod: Duration = .seconds(30)
    /// How long before the end of the background time the teardown starts.
    static let teardownMargin: TimeInterval = 5

    /// The hosts, in the saved order (a DEBUG launch's temporary host first).
    private(set) var hosts: [HostModel] = []
    /// The built-in Tailscale node that `.tailnet` hosts connect through.
    let tailnet: TailnetService
    /// Rex servers found on the built-in node's tailnet (the home banner, Settings → Hosts).
    let discovery: DiscoveryModel

    /// The window the terminal page shows. IDs can repeat across hosts, so it names the host. The
    /// page shows the window's Rex-focused pane first (the phone never moves Rex's focus).
    struct Selection: Hashable, Codable {
        let hostID: UUID
        let sessionID: String
        let windowID: String
    }
    var selection: Selection? {
        didSet {
            selectionGeneration += 1
            // Opening a window, and leaving it, counts as having looked at it.
            if oldValue != selection {
                if let oldValue { leftWindow(oldValue) }
                if let selection { markSeen(selection) }
                saveLastSelection()
                if let selection {
                    TrikeLog.log("app", "opened window \(TrikeLog.short(selection.windowID))")
                } else {
                    TrikeLog.log("app", "back to the list")
                }
            }
            // The banner belongs to the terminal page; and a block in the window on screen needs none.
            guard let notice = blockedNotice else { return }
            if selection == nil || isInSelectedWindow(notice.blockID, on: notice.hostID) {
                blockedNotice = nil
            }
        }
    }

    /// `blockID` on `hostID` is a pane of the window the page shows.
    private func isInSelectedWindow(_ blockID: String, on hostID: UUID) -> Bool {
        guard let selection, selection.hostID == hostID else { return false }
        if activeWindowHostID == hostID, activeWindow?.windowID == selection.windowID,
            activeWindow?.panes[blockID] != nil
        {
            return true
        }
        return host(hostID)?.block(blockID)?.windowID == selection.windowID
    }
    /// Opening a sheet counts as using the home: the last window is not reopened over it.
    var showingSettings = false {
        didSet { if showingSettings { cancelRestore("a sheet opened") } }
    }
    /// The activity sheet (the home's eye button, the palette).
    var showingActivity = false {
        didSet { if showingActivity { cancelRestore("a sheet opened") } }
    }
    /// The command palette (the home's search button, ⌘K).
    var showingPalette = false {
        didSet { if showingPalette { cancelRestore("a sheet opened") } }
    }
    /// The network diagnostics sheet (host menu → Network Diagnostics).
    var showingNetworkDiagnostics = false {
        didSet { if showingNetworkDiagnostics { cancelRestore("a sheet opened") } }
    }
    /// The found Rex servers' checklist (the home banner with several).
    var showingDiscovery = false {
        didSet { if showingDiscovery { cancelRestore("a sheet opened") } }
    }
    /// Settings open on the add-host form (the onboarding's Add a Host Manually, the palette).
    /// The settings sheet clears it.
    var settingsAddsHost = false
    /// The names of the hosts the onboarding just added, while its last step shows them: it stays
    /// up until the user leaves it.
    var onboardingAdded: [String] = []
    /// No hosts (or the onboarding's last step): the onboarding shows instead of the home. Not a
    /// one-time flag: removing every host brings it back.
    var showsOnboarding: Bool { hosts.isEmpty || !onboardingAdded.isEmpty }
    /// The terminal whose machine the file browser shows (⋯ → Files, the palette's Files), or
    /// whose working directory's changes (⋯ → View Changes).
    struct FilesTarget: Identifiable, Hashable {
        let hostID: UUID
        let sessionID: String
        let blockID: String
        var start: FileBrowser.Start = .files
        var id: Self { self }
    }
    /// The file browser sheet, while it is open.
    var browsingFiles: FilesTarget?

    /// A page on the Mac's own loopback, shown in the in-app browser through a port forward:
    /// `port` on the machine of `sessionID`'s blocks (dialled at `targetHost` there), opened at
    /// `path` (with its query and fragment), over `scheme`. `directURL` (DEBUG launch only) loads
    /// a URL as it is, without a forward.
    struct BrowserTarget: Identifiable {
        let id = UUID()
        let hostID: UUID
        let sessionID: String
        let port: Int
        let targetHost: String
        var scheme = "http"
        var path = "/"
        var directURL: URL?
    }
    /// The in-app browser sheet, while it is open.
    var browsing: BrowserTarget? {
        didSet { if browsing != nil { cancelRestore("a sheet opened") } }
    }

    /// Opens `port` on `host`'s machine in the in-app browser (the ports chip). `targetHost`: what
    /// the tunnel dials there (`ForwardablePort.targetHost`).
    func openBrowser(port: Int, targetHost: String, path: String = "/", sessionID: String, on host: HostModel) {
        browsing = BrowserTarget(hostID: host.id, sessionID: sessionID, port: port, targetHost: targetHost, path: path)
    }

    /// A link to the Mac's own loopback (`http://localhost:3000/x`), opened through a forward to
    /// its port. The forward dials `::1` for an IPv6 loopback link, or a port the panes listen on
    /// only there (`known`); else `127.0.0.1`.
    func openForwarded(_ url: URL, sessionID: String, on host: HostModel, known: [ForwardablePort]) {
        let scheme = url.scheme?.lowercased() == "https" ? "https" : "http"
        let port = url.port ?? (scheme == "https" ? 443 : 80)
        guard (1...65535).contains(port) else { return }
        let bare = (url.host(percentEncoded: false) ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let targetHost = known.first { $0.port == port }?.targetHost ?? (bare == "::1" ? "::1" : "127.0.0.1")
        var path = url.path(percentEncoded: true)
        if path.isEmpty { path = "/" }
        if let query = url.query(percentEncoded: true) { path += "?" + query }
        if let fragment = url.fragment(percentEncoded: true) { path += "#" + fragment }
        browsing = BrowserTarget(
            hostID: host.id, sessionID: sessionID, port: port, targetHost: targetHost, scheme: scheme, path: path)
    }

    /// The file browser for the open terminal page's focused pane (the page's focus, else Rex's).
    func browseFilesInOpenTab() {
        guard let selection, let host = host(selection.hostID) else { return }
        var blockID: String?
        if activeWindowHostID == selection.hostID, activeWindow?.windowID == selection.windowID {
            blockID = activeWindow?.focusedPane
        }
        let window = host.window(selection.windowID, in: selection.sessionID)
        guard let blockID = blockID ?? window?.focusedPane?.id ?? window?.panes.first?.id else { return }
        browsingFiles = FilesTarget(hostID: host.id, sessionID: selection.sessionID, blockID: blockID)
    }
    /// Settings open on this host's form (the host header's Edit Host). The settings sheet clears it.
    var settingsEditsHost: UUID?
    /// The collapsed session sections, by `collapseKey` (remembered across launches).
    private(set) var collapsedSessionKeys: Set<String> = []
    /// The hosts whose sessions are folded away (remembered across launches).
    private(set) var collapsedHostIDs: Set<UUID> = []
    /// The colors for blocks that have none (`rememberTheme`).
    @ObservationIgnored private var preferredTheme: RexTheme?
    /// `preferredTheme`, observed: the appearance preview follows the Mac's colors as they arrive.
    private(set) var macColors: RexTheme?
    /// Per window: the last news (done, blocked, error) and when the user last looked. Saved
    /// (`unreadKey`) a moment after each change.
    private(set) var unread = UnreadLedger()
    @ObservationIgnored private var unreadSave: Task<Void, Never>?
    /// The open window was marked unread: leaving it does not count as having looked at it.
    @ObservationIgnored private var keptUnread: String?
    /// When each host's lists first loaded on this install. What a first sync finds already done
    /// or waiting (a fresh install, a newly added host) is not news; only what changed after it.
    @ObservationIgnored private var firstSynced: [UUID: Date] = [:]
    /// The app shortcut run in this turn of the run loop: the same press can arrive both as a
    /// SwiftUI shortcut and through the terminal (`handleShortcut`).
    @ObservationIgnored private var recentShortcut: AppKey?

    /// The banner for a block that just started to need the user (another block than the open one).
    struct BlockedNotice: Identifiable, Equatable {
        let id = UUID()
        let hostID: UUID
        let blockID: String
        /// "session · tab"
        let place: String
        /// "Waiting for permission" (what the block waits for), or "Error".
        let waiting: String
        /// The program's words about it ("Allow Bash?").
        let detail: String?
    }
    private(set) var blockedNotice: BlockedNotice?
    /// "Keep Screen On in Terminal": no auto-lock while a terminal page is on screen (default on).
    var keepScreenOn: Bool {
        didSet {
            UserDefaults.standard.set(keepScreenOn, forKey: Self.keepScreenOnKey)
            updateIdleTimer()
        }
    }

    /// The terminal's colors, font and size (Settings → Appearance), saved under
    /// `AppearanceSettings.defaultsKey`. Every terminal follows at once (`GhosttyBridge.look`).
    var appearance: AppearanceSettings {
        didSet {
            guard appearance != oldValue else { return }
            appearance.save(to: UserDefaults.standard)
            updateTerminalLook()
        }
    }
    /// The phone's appearance is dark (the root view's color scheme, before the terminal page
    /// makes its own follow the terminal's paper): it picks the library's dark or light theme.
    var systemDark = true {
        didSet { if systemDark != oldValue { updateTerminalLook() } }
    }

    /// The library theme the terminals show now; nil while they follow the Mac.
    var libraryTheme: LibraryTheme? {
        guard appearance.colors == .library else { return nil }
        let name = systemDark ? appearance.darkTheme : appearance.lightTheme
        return ThemeLibrary.resolve(name, dark: systemDark)
    }

    /// The colors the settings' preview shows: the library theme, else the Mac's last seen colors.
    var terminalPreviewTheme: RexTheme? {
        libraryTheme?.colors ?? macColors
    }

    private func updateTerminalLook() {
        GhosttyBridge.look = TerminalLook(
            colors: libraryTheme, fontFamilies: appearance.font.families, fontSize: appearance.fontSize)
    }

    /// The terminal page's window while one is open. The screen stays awake while there is one
    /// (and the setting is on, and the app is in the foreground).
    @ObservationIgnored private(set) var activeWindow: WindowSession? {
        didSet { updateIdleTimer() }
    }
    /// The host of `activeWindow`.
    @ObservationIgnored private(set) var activeWindowHostID: UUID?
    /// Bumped on every background/foreground change; queued work from an older phase skips its
    /// remaining steps.
    @ObservationIgnored private var phaseGeneration = 0
    /// The open terminal's `park()` from the last `didEnterBackground()`. Kept apart from
    /// `graceTask`, so cancelling the grace wait never cuts the give-back short.
    @ObservationIgnored private var parkTask: Task<Void, Never>?
    /// Waits for `parkTask`, then the grace period, then runs `endGrace`.
    @ObservationIgnored private var graceTask: Task<Void, Never>?
    @ObservationIgnored private var graceBackgroundTask: BackgroundTask?
    /// The `endGrace` under way (or done); the foreground waits for it before reconnecting.
    @ObservationIgnored private var endGraceTask: Task<Void, Never>?
    /// The grace period ran out (or iOS took the time back): the connections were closed.
    @ObservationIgnored private var suspended = false
    /// The app is in the foreground (not since `didEnterBackground()`).
    @ObservationIgnored private var isActive = true
    @ObservationIgnored private let pathMonitor = NWPathMonitor()
    /// The last network path acted on: reachable, and its interfaces by name and type (the
    /// Tailscale tunnel is one), as a set so a reordering is no change.
    @ObservationIgnored private var lastPath: (satisfied: Bool, interfaces: Set<String>)?
    /// Path updates come in bursts while the network settles: act on the last one only.
    @ObservationIgnored private var pathDebounce: Task<Void, Never>?
    /// Reopening the last window at launch, or opening an intent's or a search result's target
    /// (`navigate(to:)`), while it waits for the host's lists.
    @ObservationIgnored private var restoreTask: Task<Void, Never>?
    /// What `restoreTask` does, for the log ("reopening the last window").
    @ObservationIgnored private var restoreKind = ""
    /// The hosts, sessions and tabs Shortcuts, Siri and Spotlight know (saved after each sync).
    @ObservationIgnored let entities = EntityStore()

    /// The home should show `hostID` (an intent or a search result for a host, or one whose tab
    /// could not open): the root view brings the list up, the list scrolls to the host
    /// (`takeHomeRequest`). Set by `navigate(to:)` only (AppModel+Navigation.swift).
    struct HomeRequest: Equatable {
        let id = UUID()
        let hostID: UUID
    }
    var homeRequest: HomeRequest?
    /// The last `homeRequest` each view acted on, by view.
    @ObservationIgnored var homeRequestsTaken: [String: UUID] = [:]

    init() {
        // First: everything after this logs.
        DiagnosticsLog.shared.install()
        let tailnet = TailnetService()
        self.tailnet = tailnet
        discovery = DiscoveryModel(tailnet: tailnet)
        DiagnosticsRecorder.shared.restore()
        MetricsStore.shared.start()
        // Hold to talk listens in the language the keyboard last used.
        KeyboardLanguage.shared.start()
        keepScreenOn = UserDefaults.standard.object(forKey: Self.keepScreenOnKey) as? Bool ?? true
        preferredTheme = Self.loadPreferredTheme()
        macColors = preferredTheme
        GhosttyBridge.expectedMacTheme = preferredTheme
        var appearance = AppearanceSettings.load(from: UserDefaults.standard)
        #if DEBUG
            // For this run only (never saved unless changed in the app).
            DebugLaunch.current.applyAppearance(to: &appearance)
        #endif
        self.appearance = appearance
        unread = Self.loadUnread()
        firstSynced = Self.loadFirstSynced()
        var saved = HostStore.load(from: UserDefaults.standard)
        #if DEBUG
            // Simulator checks (Debug/DebugLaunch.swift): `TRIKE_ENDPOINT` adds a temporary host
            // for this run (not saved); `home-empty` and `TRIKE_DEBUG_SESSIONS` leave the saved
            // ones out; the other keys open a window or a screen.
            let debugLaunch = DebugLaunch.current
            if debugLaunch.leavesSavedHostsOut { saved = [] }
        #endif
        var hosts = saved.map(makeHostModel)
        #if DEBUG
            if let endpoint = debugLaunch.endpoint, debugLaunch.screen?.onboardingStep == nil {
                let debug = makeHostModel(
                    Host(
                        id: Self.debugHostID(endpoint.base), name: debugLaunch.hostName ?? "Debug",
                        address: endpoint.base, route: .system))
                debug.isTemporary = true
                hosts.insert(debug, at: 0)
            }
        #endif
        self.hosts = hosts
        discovery.hosts = { [weak self] in self?.hosts.map(\.host) ?? [] }
        discovery.addHost = { [weak self] host in self?.addHost(host) }
        // Hosts that are gone (a Debug host of another endpoint) need no first sync; not for a run
        // that leaves the saved hosts out.
        let ids = Set(hosts.map(\.id))
        if !Self.debugKeepsHomeEmpty, firstSynced.keys.contains(where: { !ids.contains($0) }) {
            firstSynced = firstSynced.filter { ids.contains($0.key) }
            saveFirstSynced()
        }
        collapsedSessionKeys = Self.loadCollapsedSessions(legacyHostID: saved.first?.id)
        collapsedHostIDs = Self.loadCollapsedHosts()
        updateTerminalLook()
        GhosttyBridge.onFontSizeChosen = { [weak self] size in self?.appearance.fontSize = size }
        // Staged copies from an earlier run (nothing is uploading yet).
        Attachments.clearStaging()
        startPathMonitor()
        // Before the hosts: a `.tailnet` host's first connect waits for the node.
        startTailnet()
        // No hosts: the onboarding shows instead of the home (`RootView`).
        for host in hosts { Task { await host.start() } }
        // Entries (and search items) of hosts that are gone; not for a run that leaves the saved
        // hosts out.
        if !Self.debugKeepsHomeEmpty { entities.keep(hosts: hosts.map(\.id)) }
        #if DEBUG
            applyDebugLaunch(debugLaunch)
        #endif
        startRestore()
        // An intent that launched the app may have arrived already; it replaces the restore.
        NavigationInbox.attach(self)
        // Stored once: drops keys of hosts that are gone (an earlier run's Debug host) and saves
        // older versions' bare IDs, migrated, in the new form, so they are not mapped again on the
        // next launch.
        if !Self.debugKeepsHomeEmpty { pruneCollapsed(store: true) }
    }

    /// `TRIKE_DEBUG_SCREEN=home-empty`, `onboarding-<n>` or `TRIKE_DEBUG_SESSIONS`: the saved hosts
    /// are left out for this run, so no pruning of the saved folds (which would drop every saved
    /// host's).
    private static var debugKeepsHomeEmpty: Bool {
        #if DEBUG
            DebugLaunch.current.leavesSavedHostsOut
        #else
            false
        #endif
    }

    // MARK: server

    /// The app's version, as the hello's `client.version` gives it.
    nonisolated static let appVersion =
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"

    /// Opens a control connection as this app (`kind: "app"`). `reconnectToken` (a secret, never
    /// logged) continues the client after a drop; nil starts a new one.
    /// `logTag` names the host in the log lines (`HostModel.logTag`).
    nonisolated static func connect(to endpoint: ServerEndpoint, reconnectToken: String? = nil, logTag: String)
        async throws -> ControlClient
    {
        try await ControlClient.connect(
            to: endpoint, kind: "app", name: "Trike", platform: "ios", version: appVersion, timeout: .seconds(15),
            reconnectToken: reconnectToken, logTag: logTag)
    }

    /// "Test Connection": connects, reads `api_revision`, closes.
    nonisolated static func testConnection(to endpoint: ServerEndpoint) async throws -> Int {
        let control = try await connect(to: endpoint, logTag: "test")
        let revision = control.apiRevision
        await control.close()
        return revision
    }

    // MARK: hosts

    func host(_ id: UUID) -> HostModel? { hosts.first { $0.id == id } }

    /// The endpoint a host connects to, asked for on every connect: `.system` dials the address
    /// directly; `.tailnet` goes through the built-in node's SOCKS5 proxy (its port and
    /// credentials change when the proxy or the node restarts).
    func endpointResolver(for host: Host) -> @Sendable () async throws -> ServerEndpoint {
        let address = host.address
        switch host.route {
        case .system: return { try ServerEndpoint(address) }
        case .tailnet:
            let tailnet = tailnet
            return { try await tailnet.endpoint(for: address) }
        }
    }

    private func makeHostModel(_ host: Host) -> HostModel {
        let model = HostModel(host: host, endpoint: endpointResolver(for: host))
        model.onAttention = { [weak self] host, raised in self?.attention(on: host, raised: raised) }
        model.onWindowNews = { [weak self] host, news, quiet in
            self?.windowNews(on: host, news, quiet: quiet)
            self?.entities.listsChanged(host)
        }
        model.onToast = { [weak self] toast in self?.toast = toast }
        return model
    }

    /// The saved hosts (not the temporary one), in order.
    private func saveHosts() {
        HostStore.save(hosts.filter { !$0.isTemporary }.map(\.host), to: UserDefaults.standard)
    }

    func addHost(_ host: Host) {
        let model = makeHostModel(host)
        hosts.append(model)
        saveHosts()
        Task { await model.start() }
    }

    /// A new name only renames; a new address or route replaces the host's connection (an open
    /// terminal on it closes first, giving its block back on the old connection).
    func updateHost(_ host: Host) {
        guard let index = hosts.firstIndex(where: { $0.id == host.id }) else { return }
        let old = hosts[index]
        guard old.host.address != host.address || old.host.route != host.route else {
            old.rename(host.name)
            saveHosts()
            entities.listsChanged(old)
            return
        }
        let terminal = leaveTerminal(on: host.id)
        let model = makeHostModel(host)
        model.isTemporary = old.isTemporary
        hosts[index] = model
        saveHosts()
        Task {
            await terminal?.close()
            await old.shutdown()
            await model.start()
        }
    }

    /// Removes a host at once; an open terminal on it closes (and gives its block back) before
    /// its connection goes.
    func removeHost(_ id: UUID) {
        guard let model = host(id) else { return }
        let terminal = leaveTerminal(on: id)
        dropUploads(on: id)
        hosts.removeAll { $0.id == id }
        saveHosts()
        pruneCollapsed()
        if firstSynced.removeValue(forKey: id) != nil { saveFirstSynced() }
        entities.remove(host: id)
        Task {
            await terminal?.close()
            await model.shutdown()
        }
    }

    func moveHosts(from source: IndexSet, to destination: Int) {
        hosts.move(fromOffsets: source, toOffset: destination)
        saveHosts()
    }

    /// Stops keeping the host connected (remembered): its lists stay as cached, without statuses.
    func disconnect(_ host: HostModel) async {
        let terminal = leaveTerminal(on: host.id)
        dropUploads(on: host.id)
        await terminal?.close()
        await host.disconnect()
        saveHosts()
    }

    func reconnect(_ host: HostModel) async {
        await host.reconnect()
        saveHosts()
    }

    /// Leaves anything that shows `hostID`: the selection, its banner, and the open window,
    /// which is returned for the caller to close (it gives its blocks back, so close it while the
    /// connection is still up; the page's own close, when it disappears, then does nothing).
    private func leaveTerminal(on hostID: UUID) -> WindowSession? {
        if selection?.hostID == hostID { selection = nil }
        if blockedNotice?.hostID == hostID { blockedNotice = nil }
        // Its Undo would go to a host that is going away (or must not reconnect).
        if toast?.undoHostID == hostID { toast = nil }
        guard activeWindowHostID == hostID, let window = activeWindow else { return nil }
        activeWindow = nil
        activeWindowHostID = nil
        return window
    }

    // MARK: restoring the last window

    private func saveLastSelection() {
        guard let selection, let data = try? JSONEncoder().encode(selection) else {
            UserDefaults.standard.removeObject(forKey: Self.lastSelectionKey)
            return
        }
        UserDefaults.standard.set(String(decoding: data, as: UTF8.self), forKey: Self.lastSelectionKey)
    }

    private static func loadLastSelection() -> Selection? {
        guard let json = UserDefaults.standard.string(forKey: lastSelectionKey) else { return nil }
        return try? JSONDecoder().decode(Selection.self, from: Data(json.utf8))
    }

    /// Cold launch: reopens the window open when the app last ran, once its host's lists have
    /// loaded (at most `restoreLoadWait`) and show it (at most `restoreWait` after that); not at
    /// all if it is gone, the host is disconnected, or the user uses the home first
    /// (`cancelRestore`). Its host and session unfold, as for a window opened from the palette.
    private func startRestore() {
        guard selection == nil, restoreTask == nil, !showingSettings, let saved = Self.loadLastSelection() else {
            return
        }
        #if DEBUG
            // A simulator check that opens a screen or a window of its own: nothing else opens. A
            // screenshot run (`TRIKE_DEBUG_SESSIONS`) on `home` wants the home itself.
            let launch = DebugLaunch.current
            if launch.openSessionID != nil || launch.navigate != nil || (launch.screen != nil && launch.screen != .home)
                || (launch.screen == .home && launch.sessions != nil)
            {
                return
            }
        #endif
        guard let host = host(saved.hostID), host.host.monitored else { return }
        TrikeLog.log("app", "waiting to reopen window \(TrikeLog.short(saved.windowID))")
        whenListed(
            on: host, kind: "reopening the last window",
            aborted: "last window not reopened: the selection or the host changed",
            find: { host in host.window(saved.windowID, in: saved.sessionID) },
            found: { [weak self] window, host in
                TrikeLog.log("app", "reopening the last window")
                self?.reveal(window, on: host)
            },
            missed: { loaded, _ in
                TrikeLog.log(
                    "app", loaded ? "last window not reopened: it is gone" : "last window not reopened: lists not loaded in time")
            })
    }

    /// Waits for `host`'s lists to load, complete and current (at most `restoreLoadWait`), then for
    /// `find` to give a window (at most `restoreWait` after that), and hands it to `found`; `missed`
    /// when the time runs out (`loaded`: the lists did load). A window found in lists shown from
    /// before (a re-sync under way) opens at once; only current lists count as saying it is gone. Neither runs when the user opens something else
    /// meanwhile, or the host goes away or is disconnected (`aborted` is logged), or the wait is
    /// cancelled (`cancelRestore`, a newer wait). One wait at a time (`restoreTask`).
    func whenListed(
        on host: HostModel, kind: String, aborted: String,
        find: @escaping @MainActor (HostModel) -> WindowSummary?,
        found: @escaping @MainActor (WindowSummary, HostModel) -> Void,
        missed: @escaping @MainActor (_ loaded: Bool, HostModel) -> Void
    ) {
        restoreTask?.cancel()
        restoreKind = kind
        let generation = selectionGeneration
        restoreTask = Task { [weak self, weak host] in
            let clock = ContinuousClock()
            var deadline = clock.now + Self.restoreLoadWait
            var loaded = false
            while clock.now < deadline {
                guard let self, !Task.isCancelled else { return }
                // The user opened something else, or the host went away or was disconnected.
                guard self.selectionGeneration == generation, let host, self.hosts.contains(where: { $0 === host }),
                    host.host.monitored
                else {
                    self.restoreTask = nil
                    TrikeLog.log("app", aborted)
                    return
                }
                if !loaded, host.listsLoaded, host.listPhase == .ready {
                    loaded = true
                    deadline = min(deadline, clock.now + Self.restoreWait)
                }
                if host.listsLoaded, let window = find(host) {
                    self.restoreTask = nil
                    found(window, host)
                    return
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard let self, !Task.isCancelled else { return }
            self.restoreTask = nil
            if let host { missed(loaded, host) }
        }
    }

    /// The user used the home (scrolled, folded a section, opened a sheet or a window) before the
    /// last window was reopened: it is not.
    func cancelRestore(_ reason: String) {
        guard let restoreTask else { return }
        restoreTask.cancel()
        self.restoreTask = nil
        TrikeLog.log("app", "\(restoreKind) cancelled: \(reason)")
    }

    // MARK: lists

    /// Pull to refresh: every monitored host at once, and a Rex discovery unless one ran within
    /// `DiscoveryModel.refreshInterval` (not waited for: a machine that does not answer takes its
    /// whole timeout).
    func refreshAll() async {
        cancelRestore("pull to refresh")
        discovery.searchIfStale(reason: "refresh", interval: DiscoveryModel.refreshInterval)
        await withTaskGroup(of: Void.self) { group in
            for host in hosts where host.host.monitored {
                group.addTask { await host.refresh() }
            }
        }
    }

    /// Opens the window that holds `block` (nothing for a block outside any window).
    func select(_ block: BlockSummary, on host: HostModel) {
        let windowID =
            block.windowID
            ?? host.windows(in: block.sessionID).first { window in window.panes.contains { $0.id == block.id } }?.id
        guard let windowID else { return }
        open(Selection(hostID: host.id, sessionID: block.sessionID, windowID: windowID))
    }

    /// Opens `window` (the page shows its Rex-focused pane first where one pane at a time fits).
    func select(_ window: WindowSummary, on host: HostModel) {
        open(Selection(hostID: host.id, sessionID: window.sessionID, windowID: window.id))
    }

    /// Shows `target`. Opening the window already shown (its row in the iPad sidebar, its card in
    /// the tab grid, its activity or palette entry) changes nothing on screen, but still counts as
    /// looking at it: its unread dot goes, a Mark as Unread on it included.
    private func open(_ target: Selection) {
        if selection == target {
            markSeen(target)
        } else {
            selection = target
        }
    }

    /// Opens `window` from outside the list (the activity view, the palette, a shortcut): its host
    /// and session unfold first, so the iPad sidebar shows the selection.
    func reveal(_ window: WindowSummary, on host: HostModel) {
        setCollapsed(host, false)
        setCollapsed(window.sessionID, on: host, false)
        select(window, on: host)
    }

    func isCollapsed(_ host: HostModel) -> Bool {
        collapsedHostIDs.contains(host.id)
    }

    /// Folds or unfolds a host's sessions in the list (remembered; dropped with the host).
    func setCollapsed(_ host: HostModel, _ collapsed: Bool) {
        var ids = collapsedHostIDs.filter { id in hosts.contains { $0.id == id } }
        if collapsed { ids.insert(host.id) } else { ids.remove(host.id) }
        storeCollapsedHosts(ids)
    }

    private func storeCollapsedHosts(_ ids: Set<UUID>) {
        guard ids != collapsedHostIDs else { return }
        collapsedHostIDs = ids
        guard let data = try? JSONEncoder().encode(ids.map(\.uuidString).sorted()) else { return }
        UserDefaults.standard.set(String(decoding: data, as: UTF8.self), forKey: Self.collapsedHostsKey)
    }

    private static func loadCollapsedHosts() -> Set<UUID> {
        guard let json = UserDefaults.standard.string(forKey: collapsedHostsKey),
            let ids = try? JSONDecoder().decode([String].self, from: Data(json.utf8))
        else { return [] }
        return Set(ids.compactMap(UUID.init(uuidString:)))
    }

    private static func collapseKey(_ hostID: UUID, _ sessionID: String) -> String {
        "\(hostID.uuidString)/\(sessionID)"
    }

    func isCollapsed(_ sessionID: String, on host: HostModel) -> Bool {
        collapsedSessionKeys.contains(Self.collapseKey(host.id, sessionID))
    }

    /// Collapses or expands a session's section. Keys of sessions that are gone are dropped
    /// meanwhile, but only against a complete, current list (not one still loading or stale);
    /// keys of hosts that are gone too.
    func setCollapsed(_ sessionID: String, on host: HostModel, _ collapsed: Bool) {
        var keys = collapsedSessionKeys
        if host.listsLoaded, host.listPhase == .ready {
            let prefix = "\(host.id.uuidString)/"
            let current = Set(host.sessions.map { Self.collapseKey(host.id, $0.id) })
            keys = keys.filter { !$0.hasPrefix(prefix) || current.contains($0) }
        }
        let key = Self.collapseKey(host.id, sessionID)
        if collapsed { keys.insert(key) } else { keys.remove(key) }
        storeCollapsed(keys)
    }

    /// Drops the keys of hosts that are gone; `store` saves even when nothing was dropped.
    private func pruneCollapsed(store: Bool = false) {
        let prefixes = Set(hosts.map { "\($0.id.uuidString)/" })
        storeCollapsed(collapsedSessionKeys.filter { key in prefixes.contains { key.hasPrefix($0) } }, force: store)
        storeCollapsedHosts(collapsedHostIDs.filter { id in hosts.contains { $0.id == id } })
    }

    private func storeCollapsed(_ keys: Set<String>, force: Bool = false) {
        guard force || keys != collapsedSessionKeys else { return }
        collapsedSessionKeys = keys
        guard let data = try? JSONEncoder().encode(keys.sorted()) else { return }
        UserDefaults.standard.set(String(decoding: data, as: UTF8.self), forKey: Self.collapsedSessionsKey)
    }

    /// The saved keys; older versions' bare session IDs become `legacyHostID`'s (the host migrated
    /// from their single server), or are dropped without one.
    private static func loadCollapsedSessions(legacyHostID: UUID?) -> Set<String> {
        guard let json = UserDefaults.standard.string(forKey: collapsedSessionsKey),
            let ids = try? JSONDecoder().decode([String].self, from: Data(json.utf8))
        else { return [] }
        return Set(
            ids.compactMap { id in
                if id.contains("/") { return id }
                return legacyHostID.map { collapseKey($0, id) }
            })
    }

    /// A host's lists changed. `raised`: blocks with a new request (blocked or error), not quiet.
    private func attention(on host: HostModel, raised: [String]) {
        // Answered elsewhere (on the Mac) meanwhile: the banner has nothing left to point at.
        if let notice = blockedNotice, notice.hostID == host.id, !Self.needsUser(host.block(notice.blockID)) {
            blockedNotice = nil
        }
        if !raised.isEmpty { needsUserAppeared(on: host, raised) }
    }

    private static func needsUser(_ block: BlockSummary?) -> Bool {
        block?.status?.state == .blocked || block?.status?.state == .error
    }

    /// Blocks that have just started to need the user: a banner on the terminal page for one of
    /// them other than the open block, with a light haptic.
    private func needsUserAppeared(on host: HostModel, _ blockIDs: [String]) {
        // Only on the terminal page, and only in the foreground (not during the grace period).
        guard isActive, selection != nil else { return }
        // Several at once (rare): the same one each time for the same set. Panes of the window on
        // screen need no banner (the pane bar shows their status).
        let candidates = blockIDs.filter { !isInSelectedWindow($0, on: host.id) }.sorted()
        guard let id = candidates.first, let block = host.block(id), Self.needsUser(block) else { return }
        let session = host.sessions.first { $0.id == block.sessionID }?.label ?? ""
        let window = block.windowID.flatMap { host.window($0, in: block.sessionID) }
        let place = [
            session.isEmpty ? String(localized: "Session") : session,
            window?.displayName ?? String(localized: "Tab"),
        ].joined(separator: " · ")
        let waiting =
            block.status?.state == .error
            ? String(localized: "Error") : block.status?.waitingLabel ?? String(localized: "Waiting")
        let detail = block.status?.text?.trimmingCharacters(in: .whitespacesAndNewlines)
        blockedNotice = BlockedNotice(
            hostID: host.id, blockID: block.id, place: place, waiting: waiting,
            detail: detail?.isEmpty == false ? detail : nil)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    /// Hides the banner; with `id`, only if it still shows that notice (a timer for an older one).
    func dismissNotice(_ id: UUID? = nil) {
        guard let notice = blockedNotice, id == nil || notice.id == id else { return }
        blockedNotice = nil
    }

    /// The banner was tapped: show that block's window, on whichever host. The current page closes
    /// (its `.id`) and gives its blocks back, and the give-back registry makes the new page's takes
    /// wait for them (same host; another host's block is another connection).
    func openNotice(_ notice: BlockedNotice) {
        blockedNotice = nil
        guard let host = host(notice.hostID), let block = host.block(notice.blockID) else { return }  // gone meanwhile
        // The iPad sidebar shows the selection.
        setCollapsed(block.sessionID, on: host, false)
        select(block, on: host)
    }

    // MARK: sheets

    /// ⌘K, from the root's shortcut or the terminal: opens the palette, or closes it when it is
    /// open. Nothing while something else is presented (a sheet, a popover, an alert): a second
    /// sheet cannot show over it.
    /// Returns false when nothing happened (something else is presented).
    @discardableResult
    func togglePalette() -> Bool {
        if showingPalette {
            showingPalette = false
        } else if !Self.isPresenting {
            showingPalette = true
        } else {
            return false
        }
        return true
    }

    /// Runs an app shortcut once per press. The terminal (`TrikeTerminalView.onAppKey`) and a
    /// SwiftUI shortcut can both receive the same press; a second delivery of the key in the same
    /// run-loop turn is taken as already handled. `perform` returns whether the shortcut applied
    /// (false lets the terminal type the key).
    func handleShortcut(_ key: AppKey, _ perform: () -> Bool) -> Bool {
        if recentShortcut == key { return true }
        guard perform() else { return false }
        recentShortcut = key
        DispatchQueue.main.async { [weak self] in self?.recentShortcut = nil }
        return true
    }

    /// Something is presented over the app's key window: a sheet, a popover or an alert.
    static var isPresenting: Bool {
        UIApplication.shared.connectedScenes.lazy.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
            .contains { $0.isKeyWindow && $0.rootViewController?.presentedViewController != nil }
    }

    // MARK: unread

    /// The unread ledger's key for a window (window IDs can repeat across hosts).
    nonisolated static func windowKey(hostID: UUID, sessionID: String, windowID: String) -> String {
        "\(hostID.uuidString)/\(sessionID)/\(windowID)"
    }

    private static func windowKey(_ selection: Selection) -> String {
        windowKey(hostID: selection.hostID, sessionID: selection.sessionID, windowID: selection.windowID)
    }

    /// The window had news (done, blocked, error) since the user last looked at it, or was marked
    /// unread.
    func isUnread(_ window: WindowSummary, on host: HostModel) -> Bool {
        unread.isUnread(windowKey: Self.windowKey(hostID: host.id, sessionID: window.sessionID, windowID: window.id))
    }

    /// Any window of `sessionID` on `host` is unread (the session header's dot).
    func hasUnread(in sessionID: String, on host: HostModel) -> Bool {
        host.windows(in: sessionID).contains { isUnread($0, on: host) }
    }

    /// Mark as Unread: the window reads as unread until it is next opened. The open window stays
    /// unread when the page leaves it.
    func markUnread(_ window: WindowSummary, on host: HostModel) {
        let key = Self.windowKey(hostID: host.id, sessionID: window.sessionID, windowID: window.id)
        unread.markUnread(windowKey: key)
        if let selection, Self.windowKey(selection) == key { keptUnread = key }
        unreadChanged()
    }

    /// Mark as Read: as if the user had looked at the window now.
    func markRead(_ window: WindowSummary, on host: HostModel) {
        let key = Self.windowKey(hostID: host.id, sessionID: window.sessionID, windowID: window.id)
        if keptUnread == key { keptUnread = nil }
        unread.markSeen(windowKey: key, at: Date())
        unreadChanged()
    }

    private func markSeen(_ selection: Selection, at date: Date = Date()) {
        let key = Self.windowKey(selection)
        if keptUnread == key { keptUnread = nil }
        unread.markSeen(windowKey: key, at: date)
        unreadChanged()
    }

    /// The page left `selection`: looked at until now, unless it was marked unread meanwhile.
    private func leftWindow(_ selection: Selection) {
        let key = Self.windowKey(selection)
        if keptUnread == key {
            keptUnread = nil
            return
        }
        unread.markSeen(windowKey: key, at: Date())
        unreadChanged()
    }

    /// An update of `host`'s lists, with the windows where a pane just became done, blocked or
    /// error. The first update on this install only records when the host first synced. Live
    /// news is dated now (Rex's clock may differ from the phone's); a quiet update's (the
    /// connection's first sync or a new one) by Rex's time, at most now, and only if after the
    /// host's first sync: older ones were there before this install looked. News older than the
    /// ledger keeps entries is dropped (its entry may have expired, and the window would read as
    /// unread again). The window on screen, in the foreground, takes it as seen at once.
    private func windowNews(on host: HostModel, _ news: [HostModel.WindowNews], quiet: Bool) {
        let now = Date()
        guard let firstSync = firstSynced[host.id] else {
            firstSynced[host.id] = now
            saveFirstSynced()
            return
        }
        let oldest = max(now.addingTimeInterval(-UnreadLedger.retention), quiet ? firstSync : .distantPast)
        var changed = false
        for item in news {
            guard let date = quiet ? item.at.map({ min($0, now) }) : now, date > oldest else { continue }
            let key = Self.windowKey(hostID: host.id, sessionID: item.sessionID, windowID: item.windowID)
            let wasUnread = unread.isUnread(windowKey: key)
            unread.noteNews(windowKey: key, at: date)
            if isActive, let selection, Self.windowKey(selection) == key, keptUnread != key {
                unread.markSeen(windowKey: key, at: now)
            }
            // For a diagnostics report: why a dot showed up.
            if !wasUnread, unread.isUnread(windowKey: key) {
                TrikeLog.log("app", "unread: news in window \(TrikeLog.short(item.windowID))\(quiet ? " (sync)" : "")")
            }
            changed = true
        }
        if changed { unreadChanged() }
    }

    /// Saves the ledger once changes have stopped for `unreadSaveDelay`.
    private func unreadChanged() {
        unreadSave?.cancel()
        unreadSave = Task { [weak self] in
            try? await Task.sleep(for: Self.unreadSaveDelay)
            guard !Task.isCancelled else { return }
            self?.saveUnread()
        }
    }

    private func saveUnread() {
        unreadSave?.cancel()
        unreadSave = nil
        guard let data = try? JSONEncoder().encode(unread) else { return }
        UserDefaults.standard.set(String(decoding: data, as: UTF8.self), forKey: Self.unreadKey)
    }

    /// The saved ledger; an unreadable one (corrupt, or from another version) is replaced by an
    /// empty one on the next save rather than read again on every launch.
    private func saveFirstSynced() {
        let dates = Dictionary(uniqueKeysWithValues: firstSynced.map { ($0.key.uuidString, $0.value) })
        guard let data = try? JSONEncoder().encode(dates) else { return }
        UserDefaults.standard.set(String(decoding: data, as: UTF8.self), forKey: Self.firstSyncedKey)
    }

    /// Unreadable: empty, so each host's next sync counts as its first (nothing turns unread).
    private static func loadFirstSynced() -> [UUID: Date] {
        guard let json = UserDefaults.standard.string(forKey: firstSyncedKey),
            let dates = try? JSONDecoder().decode([String: Date].self, from: Data(json.utf8))
        else { return [:] }
        return Dictionary(uniqueKeysWithValues: dates.compactMap { key, date in UUID(uuidString: key).map { ($0, date) } })
    }

    private static func loadUnread() -> UnreadLedger {
        guard let json = UserDefaults.standard.string(forKey: unreadKey) else { return UnreadLedger() }
        return (try? JSONDecoder().decode(UnreadLedger.self, from: Data(json.utf8))) ?? UnreadLedger()
    }

    // MARK: block actions

    /// A short message at the bottom of the screen; `undoHostID` adds an Undo button
    /// (`undoClose()` on that host).
    struct Toast: Identifiable, Equatable {
        let id = UUID()
        let text: String
        var undoHostID: UUID?
    }
    private(set) var toast: Toast?
    /// Bumped on every selection change (even nil → nil), so a "+" that is still waiting for its
    /// block knows the user moved on meanwhile.
    @ObservationIgnored private(set) var selectionGeneration = 0

    /// Hides the toast; with `id`, only if it still shows that one (a timer for an older one).
    func dismissToast(_ id: UUID? = nil) {
        guard let toast, id == nil || toast.id == id else { return }
        self.toast = nil
    }

    /// "+" / New Tab: a new window with one shell in `sessionID` on `host`, opened once the host
    /// lists it (unless the user opened something else meanwhile, or the host went away). Without
    /// its window ID (neither Rex's reply nor the lists had it in time), the window holding the new
    /// block is waited for a while longer; if it still does not show, a toast says so.
    func newWindow(in sessionID: String, on host: HostModel) async {
        let generation = selectionGeneration
        let block = await host.newWindow(in: sessionID) {
            setCollapsed(sessionID, on: host, false)
        }
        guard let block else { return }
        func stillWanted() -> Bool {
            hosts.contains(where: { $0 === host }) && host.host.monitored && selectionGeneration == generation
        }
        guard stillWanted() else { return }
        select(block, on: host)
        guard selectionGeneration == generation else { return }  // opened
        let clock = ContinuousClock()
        let deadline = clock.now + Self.newTabLateWait
        while clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(200))
            guard stillWanted() else { return }
            if host.windows(in: sessionID).contains(where: { $0.panes.contains { $0.id == block.id } }) {
                select(block, on: host)
                return
            }
        }
        toast = Toast(text: String(localized: "The new tab isn't listed yet. Open it from the list."))
    }

    /// How much longer "+" waits for the new tab's window when the first wait ran out.
    static let newTabLateWait: Duration = .seconds(10)

    /// Closes `block` (a pane) and ends its program, undoably. When it is the only pane of the
    /// window the page shows, the page goes back to the list and gives the block back first; a pane
    /// of a split window shown on the page closes in place, given back first too (so the size kept
    /// for an undo is the Mac's), and comes back if the close fails.
    func closeBlock(_ block: BlockSummary, on host: HostModel) async {
        let windowID =
            block.windowID
            ?? host.windows(in: block.sessionID).first { window in window.panes.contains { $0.id == block.id } }?.id
        let window = windowID.flatMap { host.window($0, in: block.sessionID) }
        let onlyPane = (window?.panes.count ?? 1) <= 1
        if onlyPane, let open = selection, open.hostID == host.id, open.windowID == windowID {
            selection = nil
            // The page's own close (when it disappears) then does nothing.
            // `close()` waits for the give-back at most for the session's give-back deadline (3 s):
            // past it the disown and resize-back may still be in flight when `block.close` goes out
            // (harmless: a `not_found` resize in the log).
            if let active = activeWindow, activeWindowHostID == host.id, active.windowID == windowID {
                activeWindow = nil
                activeWindowHostID = nil
                await active.close()
            }
        }
        var released: WindowSession?
        if let active = activeWindow, activeWindowHostID == host.id, active.panes[block.id] != nil {
            await active.release(blockID: block.id)
            released = active
        }
        let closed = await host.closeBlock(block)
        if !closed { released?.readmit(blockID: block.id) }
    }

    /// The host menu's New Session: a session with one shell window, opened once the host lists
    /// it (unless the user opened something else meanwhile, or the host went away); a toast if it
    /// does not show in time. The host is unfolded so the list shows it too.
    func newSession(on host: HostModel) async {
        let generation = selectionGeneration
        guard let created = await host.newSession() else { return }
        setCollapsed(host, false)
        let clock = ContinuousClock()
        let deadline = clock.now + HostModel.newBlockWait + Self.newTabLateWait
        while clock.now < deadline {
            guard hosts.contains(where: { $0 === host }), host.host.monitored, selectionGeneration == generation
            else { return }
            if let window = host.window(created.windowID, in: created.sessionID) {
                setCollapsed(created.sessionID, on: host, false)
                select(window, on: host)
                return
            }
            try? await Task.sleep(for: .milliseconds(200))
        }
        toast = Toast(text: String(localized: "The new session isn't listed yet. Open it from the list."))
    }

    /// Ends `sessionID` on `host` (every program in it stops), undoably. An open terminal page in
    /// it goes back to the list and gives its panes back first.
    func endSession(_ sessionID: String, on host: HostModel) async {
        if let open = selection, open.hostID == host.id, open.sessionID == sessionID {
            selection = nil
        }
        if let active = activeWindow, activeWindowHostID == host.id, active.sessionID == sessionID {
            activeWindow = nil
            activeWindowHostID = nil
            await active.close()
        }
        await host.destroySession(sessionID)
    }

    /// Closes `window` with its panes and ends their programs, undoably. An open terminal page on
    /// it goes back to the list and gives its block back first.
    func closeWindow(_ window: WindowSummary, on host: HostModel) async {
        // The window's panes now, as well as when the row was drawn (a pane may have moved in).
        let current = host.window(window.id, in: window.sessionID)?.panes ?? []
        let paneIDs = Set((window.panes + current).map(\.id))
        func inWindow(_ blockID: String) -> Bool {
            paneIDs.contains(blockID) || host.block(blockID)?.windowID == window.id
        }
        if let open = selection, open.hostID == host.id, open.windowID == window.id {
            selection = nil
        }
        if let active = activeWindow, activeWindowHostID == host.id,
            active.windowID == window.id || active.panes.keys.contains(where: inWindow)
        {
            activeWindow = nil
            activeWindowHostID = nil
            await active.close()
        }
        await host.closeWindow(window)
    }

    /// Undo (the toast's button): reopens the newest undoable close on the toast's host (a pane
    /// or a window). The open page's panes stay this phone's.
    func undoClose() async {
        let hostID = toast?.undoHostID
        dismissToast()
        guard let hostID, let host = host(hostID) else { return }
        await host.undoClose(keeping: { [weak self] in
            guard let self, activeWindowHostID == hostID, let window = activeWindow else { return [] }
            return Set(window.panes.keys)
        })
    }

    // MARK: terminal

    /// The panes of `windowID` on `host`, drawing into bridges from `bridges`; nil while the host
    /// is disconnected (opening would connect it again). Nothing opens until the page applies a
    /// layout and mode. Each pane gets the remembered colors (`rememberTheme`).
    func openWindowSession(sessionID: String, windowID: String, on host: HostModel, bridges: PaneBridges)
        -> WindowSession?
    {
        guard host.host.monitored, hosts.contains(where: { $0 === host }) else { return nil }
        let window = host.openWindowSession(sessionID: sessionID, windowID: windowID, bridges: bridges)
        window.onPaneCreated = { [weak self] pane in
            guard let self else { return }
            pane.preferredTheme = preferredTheme
            pane.onTheme = { [weak self] theme in self?.rememberTheme(theme) }
        }
        activeWindow = window
        activeWindowHostID = host.id
        return window
    }

    /// A block's colors from its stream (the Mac's: Rex.app sets them on the blocks it shows).
    /// Remembered across launches and given to blocks that have none (a block made on the phone).
    private func rememberTheme(_ theme: RexTheme) {
        guard theme != preferredTheme else { return }
        preferredTheme = theme
        macColors = theme
        GhosttyBridge.expectedMacTheme = theme
        if let window = activeWindow {
            for pane in window.panes.values { pane.preferredTheme = theme }
        }
        guard let data = try? JSONEncoder().encode(theme) else { return }
        UserDefaults.standard.set(String(decoding: data, as: UTF8.self), forKey: Self.preferredThemeKey)
    }

    private static func loadPreferredTheme() -> RexTheme? {
        guard let json = UserDefaults.standard.string(forKey: preferredThemeKey) else { return nil }
        return try? JSONDecoder().decode(RexTheme.self, from: Data(json.utf8))
    }

    /// The terminal page went away: give its blocks back (the live directory sees the owner change).
    func closeWindowSession(_ window: WindowSession) {
        if activeWindow === window {
            activeWindow = nil
            activeWindowHostID = nil
        }
        Task { await window.close() }
    }

    // MARK: uploads

    /// One pane's upload: the pane is named by its host and block, so the upload goes on while
    /// the page shows another window (or none).
    struct UploadKey: Hashable {
        let hostID: UUID
        let blockID: String
    }

    /// An upload as its pill shows it.
    struct Upload: Identifiable, Equatable {
        let id: UUID
        let key: UploadKey
        let sessionID: String
        let names: [String]
        /// The latest report; nil while the connection for it is made.
        var progress: UploadProgress?
    }

    /// The uploads under way or just ended, one per pane at most.
    private(set) var uploads: [UploadKey: Upload] = [:]
    @ObservationIgnored private var uploadTasks: [UploadKey: Task<Void, Never>] = [:]
    /// Each upload's staged files, kept for Retry until it is sent, cancelled or dismissed (then
    /// the copies are removed).
    @ObservationIgnored private var uploadItems: [UploadKey: [UploadItem]] = [:]
    /// How long "Sent" stays.
    static let uploadSentShown: Duration = .seconds(2)

    /// Uploads `items` into `blockID` (a terminal of `sessionID` on `host`): Rex types their
    /// paths there once all have arrived. One upload per pane at a time; an ended one is replaced.
    /// `items` are staged copies (`Attachments`): this model removes them when the upload is over.
    func upload(_ items: [UploadItem], sessionID: String, blockID: String, on host: HostModel) {
        guard !items.isEmpty else { return }
        let key = UploadKey(hostID: host.id, blockID: blockID)
        if let current = uploads[key], Self.isUnderWay(current.progress) {
            Attachments.discard(items)
            showToast(String(localized: "An upload is already under way in this pane."))
            return
        }
        cancelUpload(key)  // an ended one: its pill and its copies go
        startUpload(items, key: key, sessionID: sessionID, on: host)
    }

    /// Stops the upload (its pill goes away) and removes its staged copies. Rex drops what had not
    /// fully arrived.
    func cancelUpload(_ key: UploadKey) {
        uploadTasks.removeValue(forKey: key)?.cancel()
        if let items = uploadItems.removeValue(forKey: key) { Attachments.discard(items) }
        uploads[key] = nil
    }

    /// Every upload on a host that is going away.
    private func dropUploads(on hostID: UUID) {
        for key in uploads.keys where key.hostID == hostID { cancelUpload(key) }
    }

    /// The same files again, from the start.
    func retryUpload(_ key: UploadKey) {
        guard let upload = uploads[key], let items = uploadItems[key], let host = host(key.hostID) else { return }
        startUpload(items, key: key, sessionID: upload.sessionID, on: host)
    }

    /// Hides an ended upload's pill.
    func dismissUpload(_ key: UploadKey) {
        guard let upload = uploads[key], !Self.isUnderWay(upload.progress) else { return }
        cancelUpload(key)
    }

    func showToast(_ text: String) {
        toast = Toast(text: text)
    }

    private static func isUnderWay(_ progress: UploadProgress?) -> Bool {
        switch progress {
        case nil, .sending?: true
        case .done?, .failed?, .unconfirmed?: false
        }
    }

    private func startUpload(_ items: [UploadItem], key: UploadKey, sessionID: String, on host: HostModel) {
        uploadTasks.removeValue(forKey: key)?.cancel()
        let id = UUID()
        uploads[key] = Upload(id: id, key: key, sessionID: sessionID, names: items.map(\.name), progress: nil)
        uploadItems[key] = items
        let blockID = key.blockID
        uploadTasks[key] = Task { [weak self, weak host] in
            // Its own background time while it runs, so leaving the app mid-upload does not
            // freeze it. The grace period's end closes the connections anyway: then (or if iOS
            // takes the time back first) the upload stops with a message and Retry.
            let background = BackgroundTask()
            background.begin(name: "trike.upload") { [weak self] in self?.stopUploadForBackground(key, id: id) }
            defer { background.end() }
            guard let host else { return }
            let control: any ControlTransport
            let endpoint: ServerEndpoint
            do {
                (control, endpoint) = try await host.uploadRoute(sessionID: sessionID)
            } catch {
                guard !Task.isCancelled else { return }
                self?.uploadProgressed(key, id: id, .failed(HostModel.describe(error)))
                return
            }
            // The reports come from the transfer's own task; the stream keeps their order.
            let (reports, sink) = AsyncStream.makeStream(of: UploadProgress.self)
            async let transfer: Void = {
                await FileTransfer.upload(
                    items, sessionID: sessionID, blockID: blockID, control: control, endpoint: endpoint
                ) { sink.yield($0) }
                sink.finish()
            }()
            // A cancelled upload's last reports (its own failure) would hide the reason it was
            // stopped for.
            for await report in reports where !Task.isCancelled {
                self?.uploadProgressed(key, id: id, report)
            }
            await transfer
        }
    }

    /// The app's connections close in the background (the grace period's end, or iOS taking the
    /// time back): every upload under way stops, keeping its staged copies for Retry.
    private func stopUploadsForBackground() {
        for (key, upload) in uploads { stopUploadForBackground(key, id: upload.id) }
    }

    private func stopUploadForBackground(_ key: UploadKey, id: UUID) {
        guard let upload = uploads[key], upload.id == id, Self.isUnderWay(upload.progress) else { return }
        TrikeLog.log("app", "upload stopped: the app is in the background")
        uploadTasks.removeValue(forKey: key)?.cancel()
        uploads[key]?.progress = .failed(String(localized: "Stopped when the app went to the background"))
    }

    private func uploadProgressed(_ key: UploadKey, id: UUID, _ progress: UploadProgress) {
        guard var upload = uploads[key], upload.id == id else { return }
        // Every 64 KiB chunk reports: the pill changes only when its percentage does.
        if case .sending(let index, let sent, let total) = progress,
            case .sending(let oldIndex, let oldSent, let oldTotal)? = upload.progress, index == oldIndex,
            Self.percent(sent, of: total) == Self.percent(oldSent, of: oldTotal)
        {
            return
        }
        upload.progress = progress
        uploads[key] = upload
        switch progress {
        case .sending:
            break
        case .done:
            uploadTasks[key] = nil
            if let items = uploadItems.removeValue(forKey: key) { Attachments.discard(items) }
            Task { [weak self] in
                try? await Task.sleep(for: Self.uploadSentShown)
                guard let self, uploads[key]?.id == id else { return }
                uploads[key] = nil
            }
        case .failed, .unconfirmed:
            uploadTasks[key] = nil
        }
    }

    /// Whole percent of `sent` in `total` (100 for an empty file).
    static func percent(_ sent: Int64, of total: Int64) -> Int {
        total > 0 ? Int(sent * 100 / total) : 100
    }

    // MARK: network

    /// Starts the node if it is on, pings the `.tailnet` hosts while in the foreground, and lets
    /// those hosts retry at once when the node comes up (rather than at the end of their backoff).
    /// The node coming up (a login, a start) also looks for Rex servers, at most every
    /// `DiscoveryModel.minimumInterval`.
    private func startTailnet() {
        tailnet.onRunning = { [weak self] in
            guard let self else { return }
            for host in hosts where host.host.route == .tailnet {
                Task { await host.networkChanged() }
            }
            discovery.searchIfStaleOrInterrupted(reason: "tailnet running")
        }
        // Off, logged out, rebuilt or suspended: a search through the old node is void.
        tailnet.onStop = { [weak self] in self?.discovery.cancelSearch() }
        tailnet.onRouteReset = { [weak self] healthy in
            guard let self else { return }
            for host in hosts where host.host.route == .tailnet {
                Task { await host.routeReset() }
            }
            if let id = activeWindowHostID, host(id)?.host.route == .tailnet { activeWindow?.networkChanged() }
            // A search probing through the old proxy starts over on the repaired one (at most once
            // until a search finishes). Not when the repair failed (it would fail again), nor for
            // the search's own health check (it goes on with the new proxy). After a rebuild the
            // node's stop cancelled the search already, and `onRunning` reruns it.
            if healthy, !discovery.isResolvingProxy, discovery.cancelSearch() {
                discovery.searchIfStaleOrInterrupted(reason: "route reset")
            }
        }
        tailnet.start()
        tailnet.startPinging { [weak self] in
            (self?.hosts ?? []).filter { $0.host.route == .tailnet && $0.host.monitored }
                .map { (id: $0.id, address: $0.host.address) }
        }
    }

    /// The path text in a host's header: the disco ping's path and latency for a `.tailnet` host
    /// ("Direct 12 ms", "DERP (tok) 180 ms"), the control connection's ping round trip for a
    /// `.system` one.
    func pathText(for host: HostModel) -> String? {
        switch host.host.route {
        case .tailnet: tailnet.lastPing[host.id].flatMap { TailnetService.pathText($0.ping) }
        case .system: host.roundTrip.map { String(localized: "\(Self.milliseconds($0)) ms") }
        }
    }

    /// A monitored host, or the open terminal's host, connects through the built-in node.
    private var usesTailnet: Bool {
        hosts.contains { $0.host.route == .tailnet && $0.host.monitored }
            || activeWindowHostID.flatMap { host($0) }?.host.route == .tailnet
    }

    static func milliseconds(_ duration: Duration) -> Int {
        let (seconds, attoseconds) = duration.components
        return Int(seconds) * 1000 + Int((Double(attoseconds) / 1e15).rounded())
    }

    private func startPathMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            let interfaces = Set(path.availableInterfaces.map { "\($0.name) \($0.type)" })
            Task { @MainActor in self?.pathChanged(satisfied: satisfied, interfaces: interfaces) }
        }
        pathMonitor.start(queue: DispatchQueue(label: "trike.path-monitor"))
    }

    /// The network came back or changed interfaces (Wi-Fi ↔ cellular, a VPN tunnel up): the open
    /// terminal retries now rather than at the end of its backoff, and so does every host's live
    /// directory that is not connected. The tunnel often needs a few seconds more than the system
    /// path; a first attempt that fails just continues the backoff from its shortest step (and the
    /// tunnel's own interface change triggers another try).
    private func pathChanged(satisfied: Bool, interfaces: Set<String>) {
        pathDebounce?.cancel()
        pathDebounce = Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            let last = lastPath
            lastPath = (satisfied, interfaces)
            // Addresses can change without the interface set changing: the node compares its own
            // fingerprint of both.
            if satisfied, isActive { tailnet.networkMayHaveChanged(interfaces: interfaces) }
            if last?.satisfied != satisfied || last?.interfaces.count != interfaces.count {
                TrikeLog.log("app", "network path \(satisfied ? "available" : "unavailable"), \(interfaces.count) interfaces")
            }
            guard satisfied, let last, !last.satisfied || last.interfaces != interfaces, isActive else { return }
            activeWindow?.networkChanged()
            for host in hosts { await host.networkChanged() }
        }
    }

    // MARK: screen

    private func updateIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = keepScreenOn && isActive && activeWindow != nil
    }

    // MARK: scene phase

    /// Parks the open terminal (block given back, connections kept) and starts the grace period
    /// at the same time. When it runs out (`graceWait()`, about 25 s in practice), or iOS takes
    /// the background time back first, `endGrace` closes everything.
    func didEnterBackground() {
        TrikeLog.log("app", "background")
        isActive = false
        // Saved now: the app may not run again before it is ended.
        if unreadSave != nil { saveUnread() }
        entities.didEnterBackground()
        updateIdleTimer()
        tailnet.didEnterBackground(interfaces: lastPath?.interfaces ?? [])
        phaseGeneration += 1
        let generation = phaseGeneration
        // Already closed (the grace period ran out and the foreground has not reconnected yet):
        // nothing to keep alive, so no background time is asked for.
        guard !suspended else { return }
        let background = BackgroundTask()
        graceBackgroundTask = background
        background.begin { [weak self] in
            // Fallback (`graceWait()` normally ends first): iOS takes the time back now. The
            // teardown is queued and the task ends at once; it finishes on the next resume.
            self?.startEndGrace(generation)
        }
        let window = activeWindow
        parkTask = Task<Void, Never> { await window?.park() }
        graceTask = Task { [weak self] in
            try? await Task.sleep(for: Self.graceWait())
            guard !Task.isCancelled else { return }
            self?.startEndGrace(generation)
        }
    }

    /// The grace period: `gracePeriod`, but over `teardownMargin` before iOS takes the background
    /// time back, so `endGrace` completes while the app still runs. iOS gives about 30 s, so the
    /// effective grace is about 25 s. Read when the wait starts; in the foreground the remaining
    /// time is huge (`.greatestFiniteMagnitude`), and `gracePeriod − teardownMargin` applies.
    private static func graceWait() -> Duration {
        let remaining = UIApplication.shared.backgroundTimeRemaining
        guard remaining.isFinite, remaining < 3600 else { return gracePeriod - .seconds(teardownMargin) }
        return min(gracePeriod, .seconds(max(0, remaining - teardownMargin)))
    }

    /// Starts `endGrace` once per background phase; not after the app came back (a newer phase).
    private func startEndGrace(_ generation: Int) {
        guard generation == phaseGeneration, !suspended else { return }
        TrikeLog.log("app", "grace period over: closing the connections")
        suspended = true
        // Before the connections close under them: a clear failure rather than "connection lost".
        stopUploadsForBackground()
        graceTask?.cancel()
        graceTask = nil
        let background = graceBackgroundTask
        graceBackgroundTask = nil
        let park = parkTask
        endGraceTask = Task { await self.endGrace(after: park, background: background) }
    }

    /// Closes everything: suspend the terminal (stream closed, block already given back), then for
    /// every host stop the live directory and close the control connection with a close frame
    /// (the client ends; the next connect is a new one), all hosts at once; then end `background`.
    /// Runs to the end even if the app comes back meanwhile; `didBecomeActive` waits for it.
    private func endGrace(after park: Task<Void, Never>?, background: BackgroundTask?) async {
        await park?.value  // the give-back first (bounded by the session's give-back deadline)
        await activeWindow?.suspend()
        await withTaskGroup(of: Void.self) { group in
            for host in hosts where host.host.monitored {
                group.addTask { await host.stop() }
            }
        }
        await tailnet.suspend()  // the node closes; the next foreground starts it again
        background?.end()
    }

    /// Back in the foreground. Within the grace period: the built-in node's health check, then
    /// unpark the terminal (after its park is done). After it: wait for `endGrace` to finish, start
    /// the node again, then reconnect the terminal (now `.suspended`) and start every monitored
    /// host's live directory again. Does nothing on an
    /// inactive → active change that never reached the background.
    func didBecomeActive() {
        // Back on the open window: what happened there meanwhile is seen now.
        if !isActive, let selection, keptUnread != Self.windowKey(selection) { markSeen(selection) }
        if !isActive { TrikeLog.log("app", suspended ? "foreground: reconnecting" : "foreground within the grace period") }
        isActive = true
        updateIdleTimer()
        guard graceBackgroundTask != nil || suspended else { return }
        phaseGeneration += 1
        let generation = phaseGeneration
        graceTask?.cancel()
        graceTask = nil
        graceBackgroundTask?.end()
        graceBackgroundTask = nil
        if suspended {
            let ending = endGraceTask
            Task {
                await ending?.value
                // Back in the background before that finished: the next foreground handles it.
                guard generation == phaseGeneration else { return }
                await tailnet.didBecomeActive(interfaces: lastPath?.interfaces ?? [])  // starts the node
                guard generation == phaseGeneration else { return }
                suspended = false
                endGraceTask = nil
                activeWindow?.reconnect()
                for host in hosts { await host.start() }
            }
        } else {
            let park = parkTask
            Task {
                await park?.value
                guard generation == phaseGeneration else { return }
                // The node's health check (and a rebind if the network changed while away), waited
                // for only when something on screen goes through the node.
                let interfaces = lastPath?.interfaces ?? []
                if usesTailnet {
                    await tailnet.didBecomeActive(interfaces: interfaces)
                    guard generation == phaseGeneration else { return }
                } else {
                    Task { await tailnet.didBecomeActive(interfaces: interfaces) }
                }
                parkTask = nil
                // The node kept running through the grace period (a restarted one searches
                // when it is running again, `startTailnet`).
                discovery.searchIfStale(reason: "foreground")
                // `unpark()` acts only on a parked session. A session that was not live when the
                // app left was suspended by `park()` instead: `reconnect()` restarts it (it does
                // nothing after a successful `unpark()`).
                activeWindow?.unpark()
                activeWindow?.reconnect()
            }
        }
    }
}

/// `beginBackgroundTask` / `endBackgroundTask`, ended exactly once.
@MainActor
final class BackgroundTask {
    private var id: UIBackgroundTaskIdentifier = .invalid

    /// `onExpire` runs when iOS takes the time back; the task is ended right after it.
    func begin(name: String = "trike.grace", onExpire: @escaping @MainActor () -> Void) {
        id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            MainActor.assumeIsolated {
                onExpire()
                self?.end()
            }
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
