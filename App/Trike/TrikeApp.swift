import CoreSpotlight
import SwiftUI
import TrikeClient
import TrikeSession

@main
struct TrikeApp: App {
    @State private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                // A Spotlight result (a host, session or tab, `SpotlightIndex`): open it, at a cold
                // launch too (`navigate` waits for the host's lists as the restore does).
                .onContinueUserActivity(CSSearchableItemActionType) { activity in
                    guard let raw = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
                        let entity = EntityID(rawValue: raw)
                    else { return }
                    TrikeLog.log("app", "opened from a search result")
                    model.navigate(to: NavigationTarget(entity: entity))
                }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background: model.didEnterBackground()
            case .active: model.didBecomeActive()
            default: break
            }
        }
    }
}

/// The home (hosts → sessions → windows) and the terminal page: a stack on iPhone, sidebar and
/// terminal on iPad. Without hosts, the onboarding instead, full screen. The app-wide sheets
/// (settings, activity, the command palette, network diagnostics, the file browser and the
/// changes view) and shortcuts (⌘K, ⌃⌘S) hang here, so they work over the home and the page alike.
struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.horizontalSizeClass) private var sizeClass
    /// The phone's appearance: it picks the theme library's dark or light theme.
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @State private var columnVisibility: NavigationSplitViewVisibility = .automatic
    /// Wider than tall: `.automatic` then shows the sidebar beside the detail (on a tall iPad it
    /// is a hidden overlay).
    @State private var wide = false
    /// The palette's choice, run once its sheet is gone (a sheet or an alert cannot show over it).
    @State private var paletteChoice: PaletteAction?
    /// The palette's Rename Tab.
    @State private var actions = BlockActionTargets()

    var body: some View {
        @Bindable var model = model
        // One container, so the sheets below stay up when the onboarding and the home swap (the
        // last host removed in Settings, the first one saved there).
        ZStack {
            if model.showsOnboarding {
                OnboardingView()
            } else {
                split
            }
        }
        .animation(.default, value: model.showsOnboarding)
        .onGeometryChange(for: Bool.self) { $0.size.width > $0.size.height } action: { wide = $0 }
        // Only while active: iOS flips the appearance to snapshot the app for the app switcher.
        .onChange(of: colorScheme, initial: true) { _, scheme in
            if scenePhase == .active { model.systemDark = scheme == .dark }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active { model.systemDark = colorScheme == .dark }
        }
        // A shortcut or search result for a host (or one that could not open): the list. Also one
        // that came before this view did (a cold launch).
        .onChange(of: model.homeRequest, initial: true) {
            if model.takeHomeRequest("root") != nil { showHome() }
        }
        // Nothing left to show in the detail: bring the list back rather than leave a hidden sidebar.
        .onChange(of: model.selection == nil) { _, none in
            if none, columnVisibility == .detailOnly {
                withAnimation { columnVisibility = .all }
            }
        }
        .background {
            // Listed in the ⌘-hold overlay. ⌘K: the palette (the terminal, which takes the keys
            // while it has the keyboard, hands it on too; `handleShortcut` runs it once per press).
            // ⌃⌘S: the standard sidebar shortcut; the visible toggle is the split view's own in the
            // sidebar, and the terminal page's top bar button.
            Button("Command Palette") { _ = model.handleShortcut(.palette) { model.togglePalette() } }
                .keyboardShortcut("k", modifiers: .command)
                .opacity(0)
                .accessibilityHidden(true)
            if sizeClass == .regular {
                Button("Toggle Sidebar", action: toggleSidebar)
                    .keyboardShortcut("s", modifiers: [.command, .control])
                    .opacity(0)
                    .accessibilityHidden(true)
            }
        }
        .overlay(alignment: .bottom) {
            if let toast = model.toast {
                ToastCapsule(
                    text: toast.text,
                    action: toast.undoHostID != nil ? (String(localized: "Undo"), { Task { await model.undoClose() } }) : nil
                )
                .padding(.horizontal, Tokens.Space.l)
                .padding(.bottom, toastLift)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .task(id: toast.id) {
                    try? await Task.sleep(for: .seconds(5))
                    guard !Task.isCancelled else { return }
                    model.dismissToast(toast.id)
                }
            }
        }
        .animation(.snappy, value: model.toast?.id)
        .sheet(isPresented: $model.showingSettings) {
            SettingsView()
        }
        .sheet(isPresented: $model.showingActivity) {
            ActivityView()
        }
        .sheet(isPresented: $model.showingPalette, onDismiss: runPaletteChoice) {
            CommandPalette { paletteChoice = $0 }
        }
        .sheet(isPresented: $model.showingNetworkDiagnostics) {
            NetworkDiagnosticsSheet()
        }
        .sheet(item: $model.browsingFiles) { target in
            if let host = model.host(target.hostID) {
                FileBrowser(host: host, sessionID: target.sessionID, blockID: target.blockID, start: target.start)
            }
        }
        .sheet(item: $model.browsing) { target in
            BrowserView(target: target)
        }
        .blockActionDialogs($actions)
    }

    /// The home beside (iPad) or under (iPhone) the terminal page.
    private var split: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            HomeView(compact: sizeClass == .compact)
        } detail: {
            if let selection = model.selection, let host = model.host(selection.hostID) {
                // The page follows the host's lists for the rest (`TerminalPage.window`).
                TerminalPage(
                    host: host, sessionID: selection.sessionID, windowID: selection.windowID,
                    compact: sizeClass == .compact,
                    sidebar: SidebarControl(hidden: sidebarHidden, toggle: toggleSidebar)
                )
                .id(selection)
            } else {
                ContentUnavailableView("Choose a Tab", systemImage: "terminal")
            }
        }
        // Nothing open when the home appears (at launch, after the onboarding): the home shows (on
        // a tall iPad `.automatic` would hide it and leave only the placeholder).
        .onAppear {
            if model.selection == nil, sizeClass == .regular { columnVisibility = .all }
            #if DEBUG
                if DebugLaunch.current.sidebarHidden, sizeClass == .regular { columnVisibility = .detailOnly }
            #endif
        }
    }

    private func runPaletteChoice() {
        guard let action = paletteChoice else { return }
        paletteChoice = nil
        switch action {
        case .openWindow(let host, let window):
            model.reveal(window, on: host)
        case .openSession(let host, let sessionID):
            if let window = host.windows(in: sessionID).first { model.reveal(window, on: host) }
        case .showHost(let host):
            model.setCollapsed(host, false)
            showHome()
        case .newSession(let host):
            Task { await model.newSession(on: host) }
        case .newTab:
            guard let open = openWindow else { return }
            Task { await model.newWindow(in: open.window.sessionID, on: open.host) }
        case .renameTab:
            guard let open = openWindow else { return }
            actions.renamingWindow = HostWindow(host: open.host, window: open.window)
        case .markUnread:
            guard let open = openWindow else { return }
            model.markUnread(open.window, on: open.host)
        case .markRead:
            guard let open = openWindow else { return }
            model.markRead(open.window, on: open.host)
        case .files:
            model.browseFilesInOpenTab()
        case .activity:
            model.showingActivity = true
        case .networkDiagnostics:
            model.showingNetworkDiagnostics = true
        case .settings:
            model.showingSettings = true
        case .addHost:
            model.settingsAddsHost = true
            model.showingSettings = true
        }
    }

    /// The tab the page shows, as the lists have it.
    private var openWindow: HostWindow? {
        guard let selection = model.selection, let host = model.host(selection.hostID),
            let window = host.window(selection.windowID, in: selection.sessionID)
        else { return nil }
        return HostWindow(host: host, window: window)
    }

    /// The list: on iPhone back from the page, on iPad the sidebar.
    private func showHome() {
        if sizeClass == .compact {
            model.selection = nil
        } else if sidebarHidden {
            withAnimation { columnVisibility = .all }
        }
    }

    /// The toast floats above the floating controls at the bottom: the home's, and the terminal
    /// page's dock.
    private var toastLift: CGFloat {
        Tokens.Size.capsule + Tokens.Space.m + Tokens.Space.s
    }

    /// The iPad sidebar is out of sight (the terminal page then shows a button for it).
    private var sidebarHidden: Bool {
        switch columnVisibility {
        case .detailOnly: true
        case .automatic: !wide
        default: false
        }
    }

    private func toggleSidebar() {
        withAnimation { columnVisibility = sidebarHidden ? .all : .detailOnly }
    }
}
