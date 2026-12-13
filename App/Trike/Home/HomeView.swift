import SwiftUI
import TrikeSession

/// The home: one list of every host → its sessions → their windows, with no screen in
/// between. A host's header shows its connection and folds its sessions; a session's header folds
/// its card and makes a window ("+"); a window row opens its Rex-focused pane, and renames or
/// closes the window (swipe or long press). Settings, Activity and Search float at the bottom.
/// Without hosts the onboarding shows instead (`RootView`).
/// No large title: on iPhone the navigation bar is hidden; the iPad sidebar keeps a small "Trike".
struct HomeView: View {
    /// The app is one column (iPhone, or a narrow iPad window): the home is a page of its own.
    /// From the root, since the iPad sidebar column calls itself compact too.
    let compact: Bool
    @Environment(AppModel.self) private var model
    @State private var actions = BlockActionTargets()
    @State private var scrollMemory = HomeScrollMemory()
    #if DEBUG
        @State private var showingIcons = DebugLaunch.current.screen == .icons
    #endif

    /// A window row's selection value (window IDs can repeat across hosts).
    struct RowID: Hashable {
        let hostID: UUID
        let sessionID: String
        let windowID: String
    }

    var body: some View {
        ScrollViewReader { proxy in
            list
                // The user scrolls: the last window is not reopened over the list.
                .onScrollPhaseChange { _, phase in
                    if phase == .interacting {
                        scrollMemory.userScrolled = true
                        model.cancelRestore("the list was scrolled")
                    }
                }
                .task { await scrollMemory.restore(model: model, proxy: proxy) }
                // A shortcut or search result for a host: its header in view (also for one that came
                // before the list did), in place of the launch's scroll restore.
                .onChange(of: model.homeRequest, initial: true) {
                    guard let request = model.takeHomeRequest("list") else { return }
                    scrollMemory.userScrolled = true
                    Task {
                        // A moment for the list to lay out (at launch it may just have appeared).
                        try? await Task.sleep(for: .milliseconds(300))
                        withAnimation { proxy.scrollTo(HomeScrollMemory.anchor(host: request.hostID), anchor: .top) }
                    }
                }
        }
    }

    private var list: some View {
        List(selection: selection) {
            if !model.discovery.newRexHosts.isEmpty {
                Section {
                    DiscoveryBanner()
                }
                .listRowBackground(Tokens.Palette.surface)
            }
            ForEach(model.hosts) { host in
                HostSections(host: host, selected: selectedRow, actions: $actions, scrollMemory: scrollMemory)
            }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(.compact)
        .scrollContentBackground(.hidden)
        .background(Tokens.Palette.page.ignoresSafeArea())
        .environment(\.defaultMinListRowHeight, Tokens.Size.row)
        .refreshable { await model.refreshAll() }
        // The last row scrolls clear of the floating controls.
        .contentMargins(.bottom, HomeControls.height, for: .scrollContent)
        .overlay(alignment: .bottom) {
            HomeControls()
        }
        // A keyboard shown for the terminal beside it (the iPad's hardware-keyboard bar, a software
        // keyboard) must not lift the sidebar: its controls stay at the bottom, on its own paper.
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .modifier(HomeNavigationBar(compact: compact))
        .overlay(alignment: .top) {
            if compact {
                // Without a navigation bar, rows scrolled up would run under the clock: the page
                // color covers the status bar.
                Tokens.Palette.page
                    .frame(height: 0)
                    .ignoresSafeArea(edges: .top)
            }
        }
        .blockActionDialogs($actions)
        .sheet(isPresented: discoverySheet) { DiscoverySheet() }
        #if DEBUG
            .sheet(isPresented: $showingIcons) { ProgramTileGallery() }
        #endif
    }

    private var discoverySheet: Binding<Bool> {
        Binding(get: { model.showingDiscovery }, set: { model.showingDiscovery = $0 })
    }

    /// The selection as a row.
    private var selectedRow: RowID? {
        guard let selection = model.selection else { return nil }
        return RowID(hostID: selection.hostID, sessionID: selection.sessionID, windowID: selection.windowID)
    }

    /// Selected by ID: an update replaces the summaries (a title or status changes), which must
    /// not count as a new selection or lose the highlight. Tapping the open window's row again (the
    /// iPad sidebar) still opens it: its unread dot goes (`AppModel.select`).
    private var selection: Binding<RowID?> {
        Binding(
            get: { selectedRow },
            set: { row in
                guard row != nil || selectedRow != nil else { return }
                guard let row, let host = model.host(row.hostID), let window = host.window(row.windowID, in: row.sessionID)
                else {
                    model.selection = nil
                    return
                }
                model.select(window, on: host)
            })
    }
}

/// iPhone: no navigation bar (the list starts at the top). iPad sidebar: a small inline "Trike".
private struct HomeNavigationBar: ViewModifier {
    let compact: Bool

    func body(content: Content) -> some View {
        if compact {
            content.toolbar(.hidden, for: .navigationBar)
        } else {
            content
                .navigationTitle(Text(verbatim: "Trike"))
                .navigationBarTitleDisplayMode(.inline)
        }
    }
}

/// One host's part of the list: its header (with the loading or error row under it), then, unless
/// folded, its sessions, each a card of window rows.
private struct HostSections: View {
    let host: HostModel
    let selected: HomeView.RowID?
    @Binding var actions: BlockActionTargets
    let scrollMemory: HomeScrollMemory
    @Environment(AppModel.self) private var model

    var body: some View {
        let monitored = host.host.monitored
        let collapsed = model.isCollapsed(host)
        let state = ListLoadingState(
            phase: host.listPhase, loaded: host.listsLoaded, lastFailure: host.listFailure,
            graceOver: host.firstLoadGraceOver)
        Section {
            if !collapsed, monitored {
                ListStatusRows(state: state) {
                    Task { await host.refresh() }
                }
                .listRowBackground(Tokens.Palette.surface)
                if state.failure == nil, state.loadingText == nil, host.listsLoaded, host.sessions.isEmpty {
                    Text("No sessions")
                        .font(Tokens.Font.body)
                        .foregroundStyle(Tokens.Palette.muted)
                        .listRowBackground(Tokens.Palette.surface)
                }
            }
        } header: {
            HostHeader(host: host, collapsed: collapsed) {
                model.cancelRestore("a section was folded")
                withAnimation(.snappy) { model.setCollapsed(host, !collapsed) }
            }
            .id(HomeScrollMemory.anchor(host: host.id))
            .onAppear { scrollMemory.appeared(HomeScrollMemory.anchor(host: host.id), model: model) }
            .onDisappear { scrollMemory.disappeared(HomeScrollMemory.anchor(host: host.id), model: model) }
        }
        // The host's sessions read as its own: no gap of a new section under the header.
        .listSectionSpacing(.custom(0))
        if !collapsed {
            ForEach(host.sessions) { session in
                SessionSection(
                    host: host, session: session, selected: selected, actions: $actions, scrollMemory: scrollMemory)
            }
        }
    }
}

/// A session's header and, unless folded, its card of window rows.
private struct SessionSection: View {
    let host: HostModel
    let session: SessionSummary
    let selected: HomeView.RowID?
    @Binding var actions: BlockActionTargets
    let scrollMemory: HomeScrollMemory
    @Environment(AppModel.self) private var model

    var body: some View {
        let monitored = host.host.monitored
        let collapsed = model.isCollapsed(session.id, on: host)
        let windows = host.windowsBySession[session.id] ?? []
        Section {
            if !collapsed {
                if windows.isEmpty {
                    Text("No tabs")
                        .font(Tokens.Font.body)
                        .foregroundStyle(Tokens.Palette.muted)
                        .listRowBackground(Tokens.Palette.surface)
                }
                ForEach(windows) { window in
                    row(window, monitored: monitored)
                }
            }
        } header: {
            SessionHeader(
                session: session, windowCount: windows.count, collapsed: collapsed,
                unread: model.hasUnread(in: session.id, on: host),
                creating: host.creatingIn == session.id, canCreate: monitored && host.creatingIn == nil,
                toggle: {
                    model.cancelRestore("a section was folded")
                    withAnimation(.snappy) { model.setCollapsed(session.id, on: host, !collapsed) }
                },
                create: { Task { await model.newWindow(in: session.id, on: host) } },
                rename: monitored ? { actions.renamingSession = HostSession(host: host, session: session) } : nil,
                end: monitored ? { actions.endingSession = HostSession(host: host, session: session) } : nil)
            .id(HomeScrollMemory.anchor(host: host.id, session: session.id))
            .onAppear { scrollMemory.appeared(anchor, model: model) }
            .onDisappear { scrollMemory.disappeared(anchor, model: model) }
        }
    }

    private var anchor: String {
        HomeScrollMemory.anchor(host: host.id, session: session.id)
    }

    @ViewBuilder private func row(_ window: WindowSummary, monitored: Bool) -> some View {
        let id = HomeView.RowID(hostID: host.id, sessionID: session.id, windowID: window.id)
        let background = selected == id ? Tokens.Palette.keyOn : Tokens.Palette.surface
        let unread = model.isUnread(window, on: host)
        Group {
            if monitored {
                NavigationLink(value: id) {
                    WindowRow(window: window, unread: unread, background: background)
                }
            } else {
                // Disconnected: opening would connect again.
                WindowRow(window: window, unread: unread, dimmed: true, background: background)
            }
        }
        .listRowBackground(background)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if monitored {
                WindowActionButtons(host: host, window: window, targets: $actions, swipe: true)
            }
        }
        .contextMenu {
            if monitored {
                WindowActionButtons(host: host, window: window, targets: $actions)
            }
        }
    }
}

/// The floating controls at the bottom: Settings and Activity in a pill on the leading side, Search
/// (the command palette) in a circle on the trailing side.
private struct HomeControls: View {
    @Environment(AppModel.self) private var model
    /// The band the controls take at the bottom of the list (the pill and its margins).
    static let height = Tokens.Size.capsule + 2 * Tokens.Space.s

    var body: some View {
        HStack(alignment: .center) {
            FloatingCapsule {
                CapsuleButton(systemImage: "gearshape", label: "Settings") {
                    model.showingSettings = true
                }
                CapsuleButton(systemImage: "eye", label: "Activity") {
                    model.showingActivity = true
                }
            }
            Spacer(minLength: Tokens.Space.l)
            FloatingCircleButton(systemImage: "magnifyingglass", label: "Search") {
                model.showingPalette = true
            }
        }
        .padding(.horizontal, Tokens.Space.l)
        .padding(.top, Tokens.Space.s)
        .padding(.bottom, Tokens.Space.s)
    }
}

/// The home's scroll position across launches: the first host or session header on
/// screen, saved a moment after the list stops changing, and scrolled back to once at launch
/// when the lists show it again (unless the user scrolls first).
@MainActor
final class HomeScrollMemory {
    static let key = "home.scrollAnchor.v1"
    /// How long the launch waits for the saved header to be listed.
    static let restoreWait: Duration = .seconds(20)

    static func anchor(host: UUID) -> String { "host:\(host.uuidString)" }
    static func anchor(host: UUID, session: String) -> String { "session:\(host.uuidString)/\(session)" }

    /// The launch's scroll back ran (or was given up): once per launch, whatever views come and go.
    private static var restoredThisLaunch = false

    /// The user scrolled the list: the launch's scroll back is not wanted any more.
    var userScrolled = false
    /// The headers on screen (as the list reports them, a little ahead of the edges).
    private var visible: Set<String> = []
    /// Until the launch's scroll back is done (or given up), what the list shows is not the
    /// user's position: nothing is saved.
    private var restoring = true
    private var saveTask: Task<Void, Never>?

    func appeared(_ anchor: String, model: AppModel) {
        visible.insert(anchor)
        changed(model)
    }

    func disappeared(_ anchor: String, model: AppModel) {
        visible.remove(anchor)
        changed(model)
    }

    private func changed(_ model: AppModel) {
        guard !restoring else { return }
        saveTask?.cancel()
        saveTask = Task { [weak self, weak model] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self, let model else { return }
            // Nothing on screen (the terminal page covers the list): keep the last position.
            guard let first = self.order(model).first(where: { self.visible.contains($0) }) else { return }
            UserDefaults.standard.set(first, forKey: Self.key)
        }
    }

    /// The headers in list order.
    private func order(_ model: AppModel) -> [String] {
        var anchors: [String] = []
        for host in model.hosts {
            anchors.append(Self.anchor(host: host.id))
            guard !model.isCollapsed(host) else { continue }
            anchors += host.sessions.map { Self.anchor(host: host.id, session: $0.id) }
        }
        return anchors
    }

    /// At launch: once the saved header is listed (at most `restoreWait`), scrolls it to the top.
    func restore(model: AppModel, proxy: ScrollViewProxy) async {
        defer { restoring = false }
        guard !Self.restoredThisLaunch else { return }
        Self.restoredThisLaunch = true
        guard let saved = UserDefaults.standard.string(forKey: Self.key) else { return }
        let clock = ContinuousClock()
        let deadline = clock.now + Self.restoreWait
        while clock.now < deadline, !Task.isCancelled, !userScrolled {
            let anchors = order(model)
            if anchors.first == saved { return }  // the top: where the list starts anyway
            if anchors.contains(saved) {
                // A moment for the list to lay out the rows it just got.
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled, !userScrolled else { return }
                proxy.scrollTo(saved, anchor: .top)
                return
            }
            try? await Task.sleep(for: .milliseconds(200))
        }
    }
}
