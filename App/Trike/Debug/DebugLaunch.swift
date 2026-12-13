#if DEBUG
    import CryptoKit
    import Foundation
    import TrikeClient
    import TrikeSession

    /// A screen the simulator check can open at launch (`TRIKE_DEBUG_SCREEN`), since taps are not
    /// available there. The raw value is what the environment key holds.
    ///
    /// To make a new screen reachable: add its case to `AppModel.presentDebugScreen(_:)` (state the
    /// model owns, such as a sheet flag), or, for state a view owns, have that view read
    /// `DebugLaunch.current.screen` when it appears.
    enum DebugScreen: String, CaseIterable, Sendable {
        case home, settings, tabgrid, menu, activity, palette
        /// No hosts (the saved ones are left out for this run): the onboarding's first step.
        case homeEmpty = "home-empty"
        /// Every program tile with each status badge (a gallery sheet over the home).
        case icons
        case keybarEditor = "keybar-editor"
        case files, diagnostics, appearance, browser, network
        /// The changes view (`ChangesView`), and a diff on top of it (`DiffView`): for the open
        /// window's focused pane with `TRIKE_OPEN_WINDOW`, else over a fixture (`ChangesFixture`).
        case changes, diff
        /// Settings → Tailscale.
        case tailscale
        /// The onboarding at that step (1 Welcome … 5 Done), the saved hosts left out for this run
        /// (`TRIKE_ENDPOINT` too): the onboarding shows only without hosts.
        case onboarding1 = "onboarding-1", onboarding2 = "onboarding-2", onboarding3 = "onboarding-3"
        case onboarding4 = "onboarding-4", onboarding5 = "onboarding-5"

        /// The onboarding step this screen opens (1…5), nil for the other screens.
        var onboardingStep: Int? {
            switch self {
            case .onboarding1: 1
            case .onboarding2: 2
            case .onboarding3: 3
            case .onboarding4: 4
            case .onboarding5: 5
            default: nil
            }
        }

        /// The run leaves the saved hosts out (the empty home, the onboarding).
        var keepsHostsEmpty: Bool { self == .homeEmpty || onboardingStep != nil }
    }

    /// The DEBUG-only launch keys for simulator checks, read once at launch:
    /// - `TRIKE_ENDPOINT`: a server address for this run only: a temporary host named "Debug"
    ///   (not saved) in front of the saved ones, with an ID derived from the address.
    /// - `TRIKE_OPEN_SESSION` + `TRIKE_OPEN_WINDOW`: open that window's page at launch, as a row tap
    ///   does. Only for a scratch session: opening takes its panes over and resizes the
    ///   Mac's panes.
    /// - `TRIKE_OPEN_SESSION` + `TRIKE_OPEN_BLOCK`: open the window holding that block, once the
    ///   lists show it.
    /// - `TRIKE_DEBUG_SCREEN`: a `DebugScreen` raw value; unknown values are ignored. `tabgrid` and
    ///   `menu` need a window open (`TRIKE_OPEN_SESSION` + `TRIKE_OPEN_WINDOW`).
    /// - `TRIKE_DEBUG_UNREAD`: a window ID to mark unread once the lists show it (any session), so
    ///   the unread dots can be seen. Only for a scratch session's windows.
    /// - `TRIKE_DEBUG_KEYBOARD=1`: act as if no hardware keyboard were attached (the simulator always
    ///   reports one), so the software-keyboard path and the key bar show; the page's focused pane
    ///   takes the keyboard when it opens. `TRIKE_DEBUG_KEYBOARD=none`: no keyboard at all (a headless
    ///   simulator reports a hardware keyboard but shows the software one): the page opens without
    ///   focusing a pane, so no keyboard covers it (screenshots).
    /// - `TRIKE_DEBUG_KEYBAR`: key bar states for screenshots, comma-separated (`KeyBar`'s
    ///   `applyDebugState`): `sticky`, `busy`, `page2`, `grid`, `joystick`, `collapsed`, `popover`; and
    ///   `light` (a light terminal paper, `GhosttyBridge.applyTheme`). For the `keybar-editor` screen:
    ///   `group=<id>` (that group's page), `new-shortcut` (the custom group's New Shortcut sheet; with
    ///   `recorded`, Control and "r" chosen; `recorded=<c>`, Control and that character), `unreadable` (the editor acts as if the saved
    ///   configuration could not be read; nothing is written unless Reset is tapped).
    /// - `TRIKE_DEBUG_UPLOAD_PILL=sending|sent|failed|unconfirmed`: the terminal page shows a fake
    ///   upload pill in that state for its focused pane (nothing is uploaded).
    /// - `TRIKE_DEBUG_COMPOSE=1`: the terminal page opens with the compose box open.
    /// - `TRIKE_DEBUG_SCREEN=files` (with `TRIKE_OPEN_SESSION` + `TRIKE_OPEN_WINDOW`): the page opens
    ///   the file browser for its focused pane. `TRIKE_DEBUG_FILES_PATH`: the folder it starts in
    ///   (instead of the terminal's working directory); `TRIKE_DEBUG_FILES_OPEN`: the name of a file
    ///   in that first folder to open once it is listed (Quick Look, or the large-file question);
    ///   `TRIKE_DEBUG_FILES_PROGRESS=1`: a fake download banner at 45% (nothing is downloaded).
    /// - `TRIKE_DEBUG_SCREEN=appearance`: Settings → Appearance. `TRIKE_DEBUG_APPEARANCE`, comma-separated,
    ///   for this run only (nothing is saved): `library` or `mac` (the terminal colors), `dark=<theme>`,
    ///   `light=<theme>`, `font=jetbrains|system`, `size=<points>`; `page=dark|light|acknowledgements|licenses`
    ///   (with the `appearance` screen: that page on top); `pinch=<points>` (the terminal page shows the
    ///   pinch capsule at that size, nothing applied). `TRIKE_DEBUG_APPEARANCE_LATER`: the same settings
    ///   keys, applied `appearanceLaterDelay` after launch as a change in the app would be (live, and
    ///   saved), to see terminals restyle in place.
    /// - `TRIKE_DEBUG_SCREEN=diagnostics`: Settings → Diagnostics; with `TRIKE_DEBUG_DIAGNOSTICS=report`,
    ///   View Report on top. `TRIKE_DEBUG_DIAGNOSTICS=record`: recording starts at launch (as Start
    ///   Recording would, for 30 minutes).
    /// - `TRIKE_DEBUG_SCREEN=browser` + `TRIKE_DEBUG_URL`: the in-app browser on that URL. A loopback
    ///   URL (`http://localhost:8765/`) with `TRIKE_OPEN_SESSION` (and no window or block key) goes
    ///   through a port forward in that session on the first host, as a localhost link does (only
    ///   on a scratch session); otherwise the URL loads as it is.
    /// - `TRIKE_DEBUG_DISCOVERY=one|many|none|searching`, optionally `,sheet`: fake Rex discovery
    ///   results (example names; no real search runs): one new Rex server; two plus a refused
    ///   machine and one that did not answer; no Rex server, two machines that did not answer; one
    ///   server found so far by a search still under way. `sheet` opens the found servers' sheet
    ///   over the home.
    /// - `TRIKE_DEBUG_CLIPBOARD`, comma-separated: `allow` or `deny` answers a clipboard question (a
    ///   program's read, a held-back paste) that way 3 s after it shows; `paste` has the terminal page's
    ///   focused pane paste two lines (`echo one`, `echo two`) through paste protection, as the key
    ///   bar's Paste does, 5 s after the page opens.
    /// - `TRIKE_DEBUG_SCREEN=changes|diff`: the changes view (and, for `diff`, a file's diff over it).
    ///   With `TRIKE_OPEN_SESSION` + `TRIKE_OPEN_WINDOW` it runs git for the page's focused pane, as
    ///   ⋯ → View Changes does (only on a scratch session); without them it shows a fixture
    ///   snapshot (no request is sent; a host is needed, e.g. `TRIKE_ENDPOINT`).
    ///   `TRIKE_DEBUG_CHANGES`, comma-separated: `staged` (the diff of a staged file, not an unstaged
    ///   one), `file=<n>` (the n-th file of the group, from 0), `commit` (the first commit on top);
    ///   for the fixture also `clean` (no changes), `truncated` (the 5 MB footer), `conflict` (a
    ///   conflicted file), `loading` (never loads), `error=norepo|nogit|timeout|missing|failed|folder`,
    ///   `refreshfail` (loaded, with a failed refresh's alert over it).
    /// - `TRIKE_DEBUG_PATH_TAP=<row>,<col>`: 5 s after the terminal page opens, its focused pane is
    ///   tapped in that cell of the viewport (from 0), as a finger's plain tap would be: a path there
    ///   is checked on the Mac and opened (only on a scratch session).
    /// - `TRIKE_DEBUG_VOICE=listening|cancel|empty|unsupported|restricted`: the terminal page shows the
    ///   hold-to-talk overlay as a held mic would (sample text; slid up to cancel; nothing heard yet; a
    ///   language without on-device recognition; speech recognition restricted). Nothing is recorded.
    ///   `TRIKE_DEBUG_VOICE_TEXT`: the heard text those states show instead of the English sample.
    /// - `TRIKE_DEBUG_NAVIGATE=<entity ID>` (`EntityID.rawValue`: `<host UUID>[|<session>[|<window>]]`),
    ///   or `changes:<tab entity ID>`: at launch, opens it as an App Intent or a Spotlight result would
    ///   (`AppModel.navigate(to:)`, through `NavigationInbox` before the model is ready). The Debug
    ///   host's UUID is `AppModel.debugHostID` of the endpoint (see `entities.v1.json`).
    /// - `TRIKE_DEBUG_SESSIONS=<label>[,<label>…]` (with `TRIKE_ENDPOINT`): for screenshots with fixture
    ///   data only (`tools/screenshots.sh`): the Debug host lists only the sessions with these labels,
    ///   and the saved hosts are left out for this run (as `home-empty` does). With
    ///   `TRIKE_DEBUG_SCREEN=home`, the last window is not reopened (without a screen key it is).
    /// - `TRIKE_DEBUG_HOST_NAME=<name>`: the Debug host's name instead of "Debug".
    /// - `TRIKE_DEBUG_SIDEBAR=hidden`: on iPad, the sidebar starts collapsed (the terminal page
    ///   alone), so a sheet over the page has nothing beside it (screenshots).
    ///
    /// The window and block keys refer to the first host (the "Debug" one when `TRIKE_ENDPOINT` is
    /// set). Malformed or empty values are ignored, as if the key were not set.
    struct DebugLaunch: Sendable {
        let endpoint: ServerEndpoint?
        let openSessionID: String?
        let openWindowID: String?
        let openBlockID: String?
        let screen: DebugScreen?
        let unreadWindowID: String?
        let keyboard: Bool
        /// `TRIKE_DEBUG_KEYBOARD=none`.
        let noKeyboard: Bool
        let keyBar: Set<String>
        let uploadPill: String?
        let compose: Bool
        let filesPath: String?
        let filesOpen: String?
        let filesProgress: Bool
        /// `TRIKE_DEBUG_APPEARANCE`, as key → value (a bare flag maps to "").
        let appearance: [String: String]
        /// `TRIKE_DEBUG_APPEARANCE_LATER`, likewise.
        let appearanceLater: [String: String]
        /// `TRIKE_DEBUG_DIAGNOSTICS=report`.
        let diagnosticsReport: Bool
        /// `TRIKE_DEBUG_DIAGNOSTICS=record`.
        let diagnosticsRecord: Bool
        /// `TRIKE_DEBUG_URL`: the browser screen's page (an http or https URL).
        let url: URL?
        /// `TRIKE_DEBUG_DISCOVERY`: "one", "many", "none" or "searching" (nil: real discovery).
        let discovery: String?
        /// `TRIKE_DEBUG_DISCOVERY=…,sheet`.
        let discoverySheet: Bool
        /// `TRIKE_DEBUG_CLIPBOARD=allow` (true) or `deny` (false).
        let clipboardAnswer: Bool?
        /// `TRIKE_DEBUG_CLIPBOARD=…,paste`.
        let clipboardPaste: Bool
        /// `TRIKE_DEBUG_CHANGES`, as key → value (a bare flag maps to "").
        let changes: [String: String]
        /// `TRIKE_DEBUG_PATH_TAP=<row>,<col>`.
        let pathTap: DebugCell?
        /// `TRIKE_DEBUG_VOICE`.
        let voice: String?
        /// `TRIKE_DEBUG_VOICE_TEXT`.
        let voiceText: String?
        /// `TRIKE_DEBUG_NAVIGATE`.
        let navigate: NavigationTarget?
        /// `TRIKE_DEBUG_SESSIONS`: the only session labels the Debug host lists (nil: all).
        let sessions: Set<String>?
        /// `TRIKE_DEBUG_HOST_NAME`.
        let hostName: String?
        /// `TRIKE_DEBUG_SIDEBAR=hidden`.
        let sidebarHidden: Bool

        static let current = DebugLaunch(environment: ProcessInfo.processInfo.environment)

        /// How long `TRIKE_OPEN_BLOCK` waits for the lists to show the block.
        static let openBlockWait: Duration = .seconds(20)

        init(environment: [String: String]) {
            func value(_ key: String) -> String? {
                guard let text = environment[key]?.trimmingCharacters(in: .whitespaces), !text.isEmpty
                else { return nil }
                return text
            }
            if let text = value("TRIKE_ENDPOINT") {
                endpoint = try? ServerEndpoint(text)
                // Never the value itself: it is a host address.
                if endpoint == nil { print("TRIKE_ENDPOINT is set but not a valid endpoint; ignoring it") }
            } else {
                endpoint = nil
            }
            openSessionID = value("TRIKE_OPEN_SESSION")
            openWindowID = value("TRIKE_OPEN_WINDOW")
            openBlockID = value("TRIKE_OPEN_BLOCK")
            screen = value("TRIKE_DEBUG_SCREEN").flatMap(DebugScreen.init(rawValue:))
            unreadWindowID = value("TRIKE_DEBUG_UNREAD")
            keyboard = value("TRIKE_DEBUG_KEYBOARD") == "1"
            noKeyboard = value("TRIKE_DEBUG_KEYBOARD") == "none"
            uploadPill = value("TRIKE_DEBUG_UPLOAD_PILL")
            compose = value("TRIKE_DEBUG_COMPOSE") == "1"
            voice = value("TRIKE_DEBUG_VOICE")
            voiceText = value("TRIKE_DEBUG_VOICE_TEXT")
            let labels = (value("TRIKE_DEBUG_SESSIONS") ?? "").split(separator: ",").map {
                $0.trimmingCharacters(in: .whitespaces)
            }.filter { !$0.isEmpty }
            sessions = labels.isEmpty ? nil : Set(labels)
            hostName = value("TRIKE_DEBUG_HOST_NAME")
            sidebarHidden = value("TRIKE_DEBUG_SIDEBAR") == "hidden"
            if let text = value("TRIKE_DEBUG_NAVIGATE") {
                let changes = text.hasPrefix("changes:")
                navigate = EntityID(rawValue: changes ? String(text.dropFirst("changes:".count)) : text).map {
                    NavigationTarget(entity: $0, changes: changes)
                }
            } else {
                navigate = nil
            }
            filesPath = value("TRIKE_DEBUG_FILES_PATH")
            filesOpen = value("TRIKE_DEBUG_FILES_OPEN")
            filesProgress = value("TRIKE_DEBUG_FILES_PROGRESS") == "1"
            func pairs(_ key: String) -> [String: String] {
                var pairs: [String: String] = [:]
                for entry in (value(key) ?? "").split(separator: ",") {
                    let parts = entry.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                    if let key = parts.first, !key.isEmpty { pairs[key] = parts.count > 1 ? parts[1] : "" }
                }
                return pairs
            }
            appearance = pairs("TRIKE_DEBUG_APPEARANCE")
            appearanceLater = pairs("TRIKE_DEBUG_APPEARANCE_LATER")
            changes = pairs("TRIKE_DEBUG_CHANGES")
            let diagnostics = pairs("TRIKE_DEBUG_DIAGNOSTICS")
            diagnosticsReport = diagnostics["report"] != nil
            diagnosticsRecord = diagnostics["record"] != nil
            url = value("TRIKE_DEBUG_URL").flatMap(URL.init(string:)).flatMap { url in
                ["http", "https"].contains(url.scheme?.lowercased() ?? "") && url.host() != nil ? url : nil
            }
            let discoveryKeys = Set(
                (value("TRIKE_DEBUG_DISCOVERY") ?? "").split(separator: ",").map {
                    $0.trimmingCharacters(in: .whitespaces)
                })
            discovery = ["one", "many", "none", "searching"].first { discoveryKeys.contains($0) }
            discoverySheet = discovery != nil && discoveryKeys.contains("sheet")
            let clipboard = Set(
                (value("TRIKE_DEBUG_CLIPBOARD") ?? "").split(separator: ",").map {
                    $0.trimmingCharacters(in: .whitespaces)
                })
            clipboardAnswer = clipboard.contains("allow") ? true : clipboard.contains("deny") ? false : nil
            clipboardPaste = clipboard.contains("paste")
            let cell = (value("TRIKE_DEBUG_PATH_TAP") ?? "").split(separator: ",").compactMap {
                Int($0.trimmingCharacters(in: .whitespaces))
            }
            pathTap = cell.count == 2 && cell.allSatisfy { $0 >= 0 } ? DebugCell(row: cell[0], column: cell[1]) : nil
            keyBar = Set(
                (value("TRIKE_DEBUG_KEYBAR") ?? "").split(separator: ",").map {
                    $0.trimmingCharacters(in: .whitespaces)
                })
        }
    }

    /// A cell of a terminal's viewport, from 0.
    struct DebugCell: Sendable {
        let row: Int
        let column: Int
    }

    extension DebugLaunch {
        /// The run leaves the saved hosts out: the empty home, the onboarding, or a screenshot run
        /// (`TRIKE_DEBUG_SESSIONS`).
        var leavesSavedHostsOut: Bool { screen?.keepsHostsEmpty == true || sessions != nil }

        /// How long after launch `TRIKE_DEBUG_APPEARANCE_LATER` applies.
        static let appearanceLaterDelay: Duration = .seconds(6)

        /// `TRIKE_DEBUG_APPEARANCE`'s settings (or `values`) over `settings`.
        func applyAppearance(to settings: inout AppearanceSettings, from values: [String: String]? = nil) {
            let appearance = values ?? self.appearance
            if appearance["library"] != nil { settings.colors = .library }
            if appearance["mac"] != nil { settings.colors = .followMac }
            if let name = appearance["dark"] { settings.darkTheme = name }
            if let name = appearance["light"] { settings.lightTheme = name }
            switch appearance["font"] {
            case "jetbrains": settings.font = .jetBrainsMono
            case "system": settings.font = .systemMonospaced
            default: break
            }
            if let size = appearance["size"].flatMap(Int.init) { settings.fontSize = AppearanceSettings.clamped(size) }
        }

        /// `pinch=<points>`.
        var appearancePinch: Int? { appearance["pinch"].flatMap(Int.init) }

        /// `page=…`: the page over Settings → Appearance.
        var appearancePage: String? { appearance["page"] }
    }

    extension AppModel {
        /// The "Debug" host's ID, the same for the same endpoint on every launch (its download
        /// cache, folded sections and first sync carry over): a name-based UUID from the address.
        static func debugHostID(_ address: String) -> UUID {
            var bytes = Array(SHA256.hash(data: Data("trike.debug-host:\(address)".utf8)).prefix(16))
            bytes[6] = (bytes[6] & 0x0F) | 0x50  // version 5 style (name-based)
            bytes[8] = (bytes[8] & 0x3F) | 0x80  // RFC 4122 variant
            return UUID(
                uuid: (
                    bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7], bytes[8], bytes[9],
                    bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
                ))
        }

        /// Applies the launch keys other than `TRIKE_ENDPOINT` (which `init` has used already).
        func applyDebugLaunch(_ launch: DebugLaunch) {
            if let sessionID = launch.openSessionID, let host = hosts.first {
                if let windowID = launch.openWindowID {
                    // The page waits for the lists to show the window.
                    selection = Selection(hostID: host.id, sessionID: sessionID, windowID: windowID)
                } else if let blockID = launch.openBlockID {
                    Task { await openDebugBlock(blockID, in: sessionID, on: host) }
                }
            }
            if let screen = launch.screen { presentDebugScreen(screen) }
            // Waits in the inbox until `init` attaches the model, as an intent at a cold launch.
            if let target = launch.navigate { NavigationInbox.open(target) }
            if launch.diagnosticsRecord { DiagnosticsRecorder.shared.start() }
            if !launch.appearanceLater.isEmpty {
                Task {
                    try? await Task.sleep(for: DebugLaunch.appearanceLaterDelay)
                    var settings = appearance
                    launch.applyAppearance(to: &settings, from: launch.appearanceLater)
                    appearance = settings
                }
            }
            if let windowID = launch.unreadWindowID, let host = hosts.first {
                Task { await markDebugUnread(windowID, on: host) }
            }
            if let kind = launch.discovery {
                discovery.fake(kind)
                if launch.discoverySheet { showingDiscovery = true }
            }
        }

        /// Waits (at most `DebugLaunch.openBlockWait`) for `host`'s lists to show `windowID`, then
        /// marks it unread.
        private func markDebugUnread(_ windowID: String, on host: HostModel) async {
            let clock = ContinuousClock()
            let deadline = clock.now + DebugLaunch.openBlockWait
            while clock.now < deadline {
                guard hosts.contains(where: { $0 === host }) else { return }
                for session in host.sessions {
                    if let window = host.window(windowID, in: session.id) {
                        markUnread(window, on: host)
                        return
                    }
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }

        /// The one place that shows a `TRIKE_DEBUG_SCREEN` the model owns. Each task that adds a
        /// screen moves its case out of the "not built yet" line.
        private func presentDebugScreen(_ screen: DebugScreen) {
            switch screen {
            case .home, .homeEmpty, .icons:
                break  // the launch screen anyway (`AppModel.init` and `HomeView` do the rest)
            case .onboarding1, .onboarding2, .onboarding3, .onboarding4, .onboarding5:
                break  // no hosts (`AppModel.init`); `OnboardingView` opens the step when it appears
            case .settings:
                showingSettings = true
            case .tailscale, .keybarEditor:
                showingSettings = true  // SettingsView opens Tailscale / Key Bar when it appears
            case .network:
                showingNetworkDiagnostics = true
            case .tabgrid, .menu, .files:
                break  // the terminal page opens them once its window is listed (`TRIKE_OPEN_WINDOW`)
            case .changes, .diff:
                // With a window, the terminal page opens it for its focused pane; else the fixture.
                if ChangesFixture.isActive, let host = hosts.first {
                    browsingFiles = FilesTarget(
                        hostID: host.id, sessionID: ChangesFixture.id, blockID: ChangesFixture.id, start: .changes)
                }
            case .activity:
                showingActivity = true
            case .palette:
                showingPalette = true
            case .appearance:
                showingSettings = true  // SettingsView opens Appearance when it appears
            case .diagnostics:
                showingSettings = true  // SettingsView opens Diagnostics when it appears
            case .browser:
                presentDebugBrowser(DebugLaunch.current)
            }
        }

        /// `TRIKE_DEBUG_SCREEN=browser`: the browser on `TRIKE_DEBUG_URL`, forwarded when it is a
        /// loopback URL and `TRIKE_OPEN_SESSION` names the session.
        private func presentDebugBrowser(_ launch: DebugLaunch) {
            guard let url = launch.url, let host = hosts.first else { return }
            if WebPage.isLoopback(url), let sessionID = launch.openSessionID, launch.openWindowID == nil,
                launch.openBlockID == nil
            {
                openForwarded(url, sessionID: sessionID, on: host, known: [])
            } else {
                browsing = BrowserTarget(
                    hostID: host.id, sessionID: "", port: url.port ?? 80, targetHost: "", directURL: url)
            }
        }

        /// Waits (at most `DebugLaunch.openBlockWait`) for `host`'s lists to show `blockID` in a
        /// window of `sessionID`, then opens that window, unless the selection changed or the host
        /// went away meanwhile.
        private func openDebugBlock(_ blockID: String, in sessionID: String, on host: HostModel) async {
            let generation = selectionGeneration
            let clock = ContinuousClock()
            let deadline = clock.now + DebugLaunch.openBlockWait
            while clock.now < deadline {
                guard selectionGeneration == generation, hosts.contains(where: { $0 === host }) else { return }
                if let window = host.windows(in: sessionID).first(where: { $0.panes.contains { $0.id == blockID } }) {
                    select(window, on: host)
                    return
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
    }
#endif
