import SwiftUI
import TrikeClient
import TrikeSession

/// The iPad sidebar as the terminal page sees it: hidden (the top bar then shows a button for it),
/// and how to show or hide it.
struct SidebarControl {
    let hidden: Bool
    let toggle: () -> Void
}

/// The terminal page of one window (a tab on the desktop): the terminal's
/// paper edge to edge, a floating top bar, and under it the window's panes. Where every pane fits
/// (at least `WindowLayout.minColumns` × `minRows` cells) the whole window is drawn as Rex lays it
/// out; otherwise one pane at a time, switched with the pane bar or a horizontal swipe. A pane can
/// be zoomed locally. Rex's focus is never moved: the page's focus (keyboard input, the outline)
/// is its own, and starts at Rex's focused pane.
struct TerminalPage: View {
    let host: HostModel
    let sessionID: String
    let windowID: String
    /// The app is one column (iPhone): the page is pushed, with a back button.
    let compact: Bool
    let sidebar: SidebarControl

    @Environment(AppModel.self) private var model
    /// The phone's appearance (the page itself follows the terminal's paper): the grid and the menu
    /// are not on the paper.
    @Environment(\.colorScheme) private var systemScheme
    @State private var bridges = PaneBridges()
    @State private var windowSession: WindowSession?
    /// `openWindowSession` refused: the host is disconnected (or gone).
    @State private var noServer = false
    /// The pane area's frame on screen as laid out: below the top bar, above the bottom controls
    /// (and above the software keyboard while it is up).
    @State private var measuredArea: CGRect = .zero
    /// The bottom controls' height as last laid out without the software keyboard.
    @State private var restingControlsHeight: CGFloat?
    /// The page's bottom edge leaving the keyboard out (`.ignoresSafeArea(.keyboard)`).
    @State private var bottomWithoutKeyboard: CGFloat = 0
    /// Settings → Keyboard: the software keyboard shrinks the terminal (a resize goes to Rex) rather
    /// than covering its bottom while the page slides it up.
    @AppStorage(TerminalPage.shrinkOnKeyboardKey) private var shrinkOnKeyboard = false
    /// The pane zoomed locally: shown alone whatever fits. Rex is never told.
    @State private var zoomedPane: String?
    /// The layout last given to the window session.
    @State private var appliedLayout: WindowLayout?
    /// The next mode change comes from the user (a switch, a zoom): applied at once rather than
    /// after the area settles.
    @State private var immediate = false
    /// Bumped on every pane switch in single-pane mode: the layout hint shows for a moment.
    @State private var hintTrigger = 0
    @State private var showingHint = false
    @State private var composeOpen = false
    @State private var composeText = ""
    @State private var composeFocused = false
    @State private var composeHandle = ComposeTextHandle()
    /// Hold to talk: the dock's mic, unless the key bar editor hid it.
    @State private var voice = VoiceInput()
    /// Read from the key bar configuration when the page opens and when the editor saves it.
    @State private var voiceShown = false
    @State private var showingVoiceDenied = false
    @State private var actions = BlockActionTargets()
    @State private var keyboard = KeyboardPresence()
    @State private var hardwareKeyboard = HardwareKeyboard()
    @State private var showingClosed = false
    /// The page's bottom edge on screen (with the system's keyboard inset, when it gives one).
    @State private var pageBottom: CGFloat = 0
    @State private var showingGrid = false
    @State private var showingMenu = false
    /// The ⋯ menu's choice, done once its sheet is gone (a dialog cannot show over it).
    @State private var menuChoice: WindowMenuAction?
    /// The attach dialog (📎 on the dock, the compose box, the key bar or the ⋯ menu).
    @State private var showingAttach = false
    /// The pane the attach dialog was opened for: the files go there, whatever has the focus by
    /// the time they are picked.
    @State private var attachTarget: String?
    /// A pinch on a terminal: the font size it has reached, shown in a capsule, and set for every
    /// pane when the fingers lift.
    @State private var pinch: Pinch?
    /// A link tapped in a pane: the link sheet.
    @State private var link: TerminalLink?
    /// The link sheet's Open via Port Forwarding: opened in the browser once the sheet is gone.
    @State private var forwardLink: URL?
    /// A program's clipboard read, or a paste held back, waiting for the user.
    @State private var clipboard = ClipboardQuestions()
    /// A tapped path (or file link) being checked on the Mac: another tap is dropped meanwhile;
    /// cancelled when the page goes away.
    @State private var pathCheck: Task<Void, Never>?
    #if DEBUG
        /// `TRIKE_DEBUG_SCREEN=tabgrid|menu` has been opened.
        @State private var debugScreenShown = false
    #endif

    /// The UserDefaults key of Settings → Keyboard → Shrink terminal when the keyboard shows.
    static let shrinkOnKeyboardKey = "keyboard.shrinkTerminal"

    /// How long the area has to be stable before a size change switches between whole and single
    /// (rotation, the sidebar and the keyboard animate through several sizes).
    private static let modeSettle: Duration = .milliseconds(250)
    /// How long the layout hint stays after a switch.
    private static let hintDuration: Duration = .milliseconds(1200)

    // MARK: state

    /// The window as the host's lists have it now (layout, names and statuses follow).
    private var window: WindowSummary? { host.window(windowID, in: sessionID) }
    private var layout: WindowLayout? { window?.layout }
    private var focusedID: String? { windowSession?.focusedPane }
    private var focusedSession: BlockSession? { focusedID.flatMap { windowSession?.panes[$0] } }
    private var focusedBridge: GhosttyBridge? { focusedID.flatMap { bridges[$0] } }
    /// The pane the title block shows: the page's focus, else Rex's.
    private var focusedSummary: BlockSummary? {
        window.flatMap { window in window.panes.first { $0.id == focusedID } ?? window.focusedPane }
    }
    /// Every pane in switching order: the tiled ones in reading order, then the floating ones.
    /// Panes given back for a close in flight (`WindowSession.release`) are left out.
    private var allPanes: [String] {
        let released = windowSession?.released ?? []
        return ((layout?.tiledBlockIDs ?? []) + (layout?.floatingBlockIDs ?? [])).filter { !released.contains($0) }
    }

    /// The terminal's background: the focused pane's, else any shown pane's.
    private var paper: UIColor? { focusedBridge?.background ?? bridges.byPane.values.first?.background }

    var body: some View {
        let paper = paper
        VStack(spacing: 0) {
            topBar(paper: paper)
            paneArea
                .overlay(alignment: .top) { banners }
                .overlay(alignment: .topTrailing) { layoutHint }
                .overlay { pinchCapsule }
                .overlay(alignment: .bottom) { voiceOverlay }
                .sensoryFeedback(.selection, trigger: pinch?.size) { old, new in old != nil && new != nil }
            VStack(spacing: 0) { bottomControls }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    if !softwareKeyboardUp { restingControlsHeight = height }
                }
        }
        // A keyboard the system does not inset the page for (the floating accessory bar over a
        // hardware keyboard on iPad): the controls and panes end above it all the same.
        .padding(.bottom, keyboardOverlap)
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY } action: { pageBottom = $0 }
        .background {
            Color.clear
                .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY } action: {
                    bottomWithoutKeyboard = $0
                }
                .ignoresSafeArea(.keyboard)
        }
        .background {
            (Color(uiColor: paper ?? GhosttyBridge.expectedPaper))
                .ignoresSafeArea()
        }
        // The floating controls and text read on the terminal's paper, light or dark.
        .environment(\.colorScheme, Self.scheme(for: paper ?? GhosttyBridge.expectedPaper))
        .toolbar(.hidden, for: .navigationBar)
        .background {
            BackSwipe()
                .frame(width: 0, height: 0)
        }
        .background { shortcuts }
        .onAppear(perform: open)
        .onDisappear(perform: close)
        .task(id: modeRequest) { await applyMode(modeRequest) }
        .onChange(of: allPanes) { _, panes in
            if let zoomed = zoomedPane, !panes.contains(zoomed) { zoomedPane = nil }
            for bridge in bridges.byPane.values { bridge.view.claimsPaneKeys = panes.count > 1 }
            // A pane that went away takes its clipboard question with it.
            clipboard.keepOnly(Set(panes))
        }
        .onChange(of: interruptiblePanes, initial: true) { _, busy in
            for (id, bridge) in bridges.byPane { bridge.view.interruptible = busy.contains(id) }
        }
        .task(id: hintTrigger) {
            guard hintTrigger > 0 else { return }
            withAnimation(.snappy) { showingHint = true }
            try? await Task.sleep(for: Self.hintDuration)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) { showingHint = false }
        }
        .task(id: windowGone) {
            guard windowGone else { return }
            // A re-sync can drop and restore the lists in a moment.
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, windowGone else { return }
            showingClosed = true
        }
        .blockActionDialogs($actions)
        .attachmentPicker(isPresented: $showingAttach, pick: uploadToTarget, refuse: { model.showToast($0) })
        .sheet(item: $link, onDismiss: openForwardLink) { link in
            LinkSheet(link: link, openForwarded: { forwardLink = $0 })
                .environment(\.colorScheme, systemScheme)
        }
        .onChange(of: paneIDs, initial: true) { _, ids in
            host.watchPorts(owner: windowID, sessionID: sessionID, blockIDs: Set(ids))
        }
        .sheet(isPresented: $showingMenu, onDismiss: runMenuChoice) {
            WindowMenu(context: menuContext, compact: compact) { action in
                menuChoice = action
                showingMenu = false
            }
            .environment(\.colorScheme, systemScheme)
        }
        #if DEBUG
            .task(id: window != nil) { await openDebugScreen() }
        #endif
        .clipboardQuestions(clipboard)
        .alert("Tab Closed", isPresented: $showingClosed) {
            Button("Back to List") { model.selection = nil }
        } message: {
            Text("Its programs have ended, and the tab is gone.")
        }
        .alert("Allow Microphone and Speech Recognition", isPresented: $showingVoiceDenied) {
            Button("Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Hold to Talk needs both. Speech is recognized on this device and never leaves it.")
        }
        .onReceive(NotificationCenter.default.publisher(for: KeyBarConfig.changed).receive(on: RunLoop.main)) { _ in
            voiceShown = KeyBarConfig.load(from: UserDefaults.standard).voice
        }
    }

    /// How far a keyboard reaches over the page's bottom edge, when the system did not inset it.
    private var keyboardOverlap: CGFloat {
        guard let top = keyboard.top, pageBottom > 0 else { return 0 }
        return max(0, pageBottom - top)
    }

    /// The software keyboard takes the bottom of the page (not a hardware keyboard's accessory bar).
    private var softwareKeyboardUp: Bool { keyboard.up && !hardwareKeyboard.attached }

    /// The pane area that decides the mode and the panes' sizes. Shrinking with the keyboard (the
    /// setting): the area as laid out. Otherwise the area the page would have without the software
    /// keyboard, so the keyboard never resizes a terminal nor switches between whole and single:
    /// from the top bar down to the page's keyboard-less bottom, less the bottom controls as they
    /// stood without it (without the keyboard this is exactly the area as laid out). With a
    /// hardware keyboard, as before: the area as laid out (a software keyboard brought up over a
    /// hardware one still shrinks it).
    private var areaSize: CGSize {
        let measured = measuredArea.size
        guard !shrinkOnKeyboard, !hardwareKeyboard.attached, let controls = restingControlsHeight,
            bottomWithoutKeyboard > 0, measured.height > 0
        else { return measured }
        let height = bottomWithoutKeyboard - keyboardOverlap - measuredArea.minY - controls
        return CGSize(width: measured.width, height: max(measured.height, height))
    }

    /// How far the panes slide up under the top bar while the software keyboard covers the bottom
    /// of the area (`visible` is the part above it, `size` the whole area): just far enough for the
    /// focused pane's lowest content (its cursor row or its last row with text, whichever is lower)
    /// to clear the keyboard and the controls above it; never more than the part covered. Without a
    /// terminal to ask, the whole covered part.
    private func keyboardShift(visible: CGSize, size: CGSize, frames: [String: CGRect]) -> CGFloat {
        let covered = size.height - visible.height
        guard !shrinkOnKeyboard, softwareKeyboardUp, covered > 0.5 else { return 0 }
        guard let id = focusedID, let bridge = bridges[id] else { return covered }
        // Read for the observation: new output re-runs this (animated, see `contentRevision`).
        _ = bridge.contentRevision
        guard let bottom = bridge.contentBottom() else { return covered }
        let frame = frames[id] ?? CGRect(origin: .zero, size: size)
        return min(covered, max(0, frame.minY + min(bottom, frame.height) - visible.height))
    }

    /// The window is no longer in the host's complete, current lists.
    private var windowGone: Bool {
        !noServer && host.listsLoaded && host.listPhase == .ready && window == nil
    }

    // MARK: top bar

    private func topBar(paper: UIColor?) -> some View {
        let leading: TopBarLeading = compact ? .back : sidebar.hidden ? .sidebar : .none
        let takenOver = windowSession?.panes.values.filter(\.takenOver) ?? []
        let sessionName = host.sessions.first { $0.id == sessionID }?.label ?? ""
        return TopBar(
            leading: leading,
            onLeading: {
                if compact { model.selection = nil } else { sidebar.toggle() }
            },
            program: focusedSummary?.program, status: focusedSummary?.status,
            title: window?.displayName ?? String(localized: "Tab"),
            sessionName: sessionName.isEmpty ? String(localized: "Session") : sessionName,
            hostName: host.host.name,
            connection: ConnectionDot.State(focusedSession?.state),
            paper: Color(uiColor: paper ?? GhosttyBridge.expectedPaper),
            takeOver: takenOver.isEmpty ? nil : { for pane in takenOver { pane.retake() } },
            showingGrid: $showingGrid,
            onMenu: { showingMenu = true },
            grid: {
                TabGrid(
                    current: AppModel.Selection(hostID: host.id, sessionID: sessionID, windowID: windowID),
                    inPopover: !compact
                )
                .environment(\.colorScheme, systemScheme)
            })
    }

    // MARK: ⋯ menu

    /// The session the page's window is in, as the lists have it.
    private var session: SessionSummary? { host.sessions.first { $0.id == sessionID } }

    /// What the ⋯ menu offers now.
    private var menuContext: WindowMenu.Context {
        let windows = host.windows(in: sessionID)
        let index = windows.firstIndex { $0.id == windowID }
        var context = WindowMenu.Context()
        context.canZoom = focusedID != nil && (zoomedPane != nil || isWhole && allPanes.count > 1)
        context.zoomed = zoomedPane != nil
        context.canSplit = window != nil && focusedSummary != nil && host.splittingIn == nil
        context.canClosePane = (window?.panes.count ?? 0) > 1 && focusedSummary != nil
        context.canCreateTab = host.creatingIn == nil
        context.canMoveLeft = index.map { $0 > 0 } ?? false
        context.canMoveRight = index.map { $0 < windows.count - 1 } ?? false
        context.hasTab = window != nil
        context.unread = window.map { model.isUnread($0, on: host) } ?? false
        context.hasSession = session != nil
        context.hardwareKeyboard = hardwareKeyboard.attached
        context.canAttach = focusedID != nil
        return context
    }

    private func runMenuChoice() {
        guard let action = menuChoice else { return }
        menuChoice = nil
        perform(action)
    }

    private func perform(_ action: WindowMenuAction) {
        switch action {
        case .splitRight: split(.horizontal)
        case .splitDown: split(.vertical)
        case .toggleZoom:
            if let id = focusedID { toggleZoom(id) }
        case .closePane:
            if let pane = focusedSummary { actions.closing = HostBlock(host: host, block: pane) }
        case .newTab:
            Task { await model.newWindow(in: sessionID, on: host) }
        case .renameTab:
            if let window { actions.renamingWindow = HostWindow(host: host, window: window) }
        case .toggleUnread:
            guard let window else { return }
            if model.isUnread(window, on: host) {
                model.markRead(window, on: host)
            } else {
                model.markUnread(window, on: host)
            }
        case .moveLeft, .moveRight:
            guard let window else { return }
            Task { await host.moveWindow(window, by: action == .moveLeft ? -1 : 1) }
        case .closeTab:
            if let window { actions.closingWindow = HostWindow(host: host, window: window) }
        case .renameSession:
            if let session { actions.renamingSession = HostSession(host: host, session: session) }
        case .endSession:
            if let session { actions.endingSession = HostSession(host: host, session: session) }
        case .files:
            guard let blockID = focusedID else { return }
            model.browsingFiles = AppModel.FilesTarget(hostID: host.id, sessionID: sessionID, blockID: blockID)
        case .changes:
            guard let blockID = focusedID else { return }
            model.browsingFiles = AppModel.FilesTarget(
                hostID: host.id, sessionID: sessionID, blockID: blockID, start: .changes)
        case .settings:
            model.showingSettings = true
        case .commandPalette:
            model.showingPalette = true
        }
    }

    /// Splits the focused pane (Rex's focus stays where it is); the new pane takes the page's
    /// focus once the layout shows it. A local zoom ends, so the split shows where it fits.
    private func split(_ direction: SplitDirection) {
        guard let window, let anchor = focusedSummary?.id else { return }
        Task {
            guard let id = await host.split(window: window, anchor: anchor, direction: direction),
                windowSession != nil, allPanes.contains(id)
            else { return }
            let before = modeRequest
            zoomedPane = nil
            show(id)
            if modeRequest != before { immediate = true }
        }
    }

    #if DEBUG
        /// `TRIKE_DEBUG_SCREEN=tabgrid|menu|files|changes|diff`: opens the grid, the menu, the file
        /// browser or the changes view (for the focused pane) once the window is listed.
        private func openDebugScreen() async {
            guard window != nil, !debugScreenShown else { return }
            let screen = DebugLaunch.current.screen
            guard screen == .tabgrid || screen == .menu || screen == .files || screen == .changes || screen == .diff
            else { return }
            // After the page has settled (a presentation during the push is dropped).
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            debugScreenShown = true
            switch screen {
            case .tabgrid: showingGrid = true
            case .menu: showingMenu = true
            case .changes, .diff: perform(.changes)
            default: perform(.files)
            }
        }
    #endif

    // MARK: panes

    private var isWhole: Bool { windowSession?.mode == .whole }

    /// The panes on screen, in layout order.
    private var shownPanes: [String] {
        guard let windowSession else { return [] }
        let ids = allPanes.filter { windowSession.panes[$0] != nil }
        // A pane the lists dropped a moment before the session did.
        return ids + windowSession.panes.keys.filter { !ids.contains($0) }.sorted()
    }

    private var paneArea: some View {
        GeometryReader { proxy in
            let visible = proxy.size
            // With the software keyboard up (and the setting off) the area keeps its keyboard-less
            // size: its bottom is covered, and the panes slide up under the top bar instead. The
            // slide follows the laid-out height, so it moves with the keyboard's own animation.
            let size = shrinkOnKeyboard || areaSize.height <= visible.height ? visible : areaSize
            let frames = isWhole ? (layout?.frames(in: size, divider: WindowLayout.divider) ?? [:]) : [:]
            let shift = keyboardShift(visible: visible, size: size, frames: frames)
            let split = isWhole && shownPanes.count > 1
            ZStack(alignment: .topLeading) {
                // The 1 pt gaps between the panes show it: the dividers.
                if split { Tokens.Palette.paneDivider }
                ForEach(shownPanes, id: \.self) { id in
                    if let session = windowSession?.panes[id], let bridge = bridges[id] {
                        let frame = frames[id] ?? CGRect(origin: .zero, size: size)
                        PaneView(bridge: bridge, session: session)
                            .id(ObjectIdentifier(session))
                            .overlay {
                                if split, id == focusedID {
                                    Rectangle()
                                        .strokeBorder(Tokens.Palette.accent, lineWidth: Tokens.Size.paneOutline)
                                        .allowsHitTesting(false)
                                }
                            }
                            .overlay(alignment: .bottomLeading) {
                                // The top bar's Take Over covers every pane; this says which ones.
                                if split, session.takenOver {
                                    BannerCapsule(
                                        text: String(localized: "In use on the Mac"), systemImage: "desktopcomputer",
                                        tint: Tokens.Palette.amber
                                    )
                                    .padding(Tokens.Space.s)
                                    .allowsHitTesting(false)
                                }
                            }
                            .accessibilityElement(children: .contain)
                            .accessibilityLabel(Text(paneLabel(id, session: session)))
                            .accessibilityAddTraits(split && id == focusedID ? .isSelected : [])
                            .frame(width: frame.width, height: frame.height)
                            .offset(x: frame.minX, y: frame.minY)
                    }
                }
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .offset(y: -shift)
            // VoiceOver: "Terminal: <tab name>" around the panes (each pane names its program).
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Text("Terminal: \(window?.displayName ?? String(localized: "Tab"))"))
        }
        // The panes slid up go under the top bar, not over it.
        .clipped()
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { measuredArea = $0 }
        .overlay { placeholder }
    }

    /// Before any pane shows: the host is disconnected, the window is not listed yet, or it has
    /// no terminal.
    @ViewBuilder private var placeholder: some View {
        if noServer {
            ContentUnavailableView {
                Label("Host disconnected", systemImage: "network.slash")
            } description: {
                Text("Long-press the host in the list to reconnect.")
            }
        } else if shownPanes.isEmpty {
            if let layout, layout.tiledBlockIDs.isEmpty, layout.floatingBlockIDs.isEmpty {
                ContentUnavailableView("No terminal in this tab", systemImage: "terminal")
            } else {
                PaneLoading(
                    text: String(localized: "Connecting"),
                    background: Color(uiColor: paper ?? GhosttyBridge.expectedPaper))
            }
        }
    }

    // MARK: modes

    private struct ModeRequest: Equatable {
        let layout: WindowLayout
        let mode: PaneMode
    }

    /// What the page should show now; nil until the session, the window and the area are there.
    private var modeRequest: ModeRequest? {
        guard let windowSession, let layout, areaSize.width > 0, areaSize.height > 0 else { return nil }
        let panes = layout.tiledBlockIDs + layout.floatingBlockIDs
        if let zoomed = zoomedPane, panes.contains(zoomed) {
            return ModeRequest(layout: layout, mode: .single(blockID: zoomed))
        }
        // Ghostty's padding comes off each pane: spread over the minimum grid, it is a larger cell.
        let raw = focusedBridge?.cellSize ?? GhosttyBridge.lastCellSize ?? GhosttyBridge.estimatedCellSize
        let padding = GhosttyBridge.surfacePadding
        let cell = CGSize(
            width: raw.width + padding.width / CGFloat(WindowLayout.minColumns),
            height: raw.height + padding.height / CGFloat(WindowLayout.minRows))
        let preferred = windowSession.focusedPane ?? window?.focusedBlockID
        return ModeRequest(
            layout: layout, mode: WindowLayout.mode(for: layout, in: areaSize, cell: cell, preferred: preferred))
    }

    /// Gives the window session the layout and mode: it opens the panes newly shown and gives back
    /// the ones no longer shown. A switch the size alone caused waits for the area to settle; the
    /// first one, a new layout and the user's switches go at once.
    private func applyMode(_ request: ModeRequest?) async {
        guard let request, let windowSession else { return }
        let previous = windowSession.mode
        guard request.mode != previous || request.layout != appliedLayout else {
            immediate = false
            return
        }
        if appliedLayout != nil, request.layout == appliedLayout, !immediate {
            try? await Task.sleep(for: Self.modeSettle)
            guard !Task.isCancelled else { return }
        }
        immediate = false
        // The first pane shown is Rex's focused one (the phone never moves Rex's focus).
        if windowSession.focusedPane == nil { windowSession.focusedPane = window?.focusedBlockID }
        windowSession.apply(layout: request.layout, mode: request.mode)
        appliedLayout = request.layout
        bridges.prune(keeping: Set(windowSession.panes.keys))
        if case .single(let now) = request.mode, case .single(let before) = previous, now != before {
            hintTrigger += 1
        }
    }

    /// Shows `id`: the page's focus moves to it (in single-pane mode the pane shown changes with
    /// it). Zoomed, the zoom moves along; a floating pane in whole-window mode shows zoomed (it has
    /// no place in the layout).
    private func show(_ id: String) {
        guard let windowSession else { return }
        let before = modeRequest
        defer { immediate = modeRequest != before }
        if zoomedPane != nil {
            zoomedPane = id
        } else if isWhole, !(layout?.tiledBlockIDs.contains(id) ?? false) {
            zoomedPane = id
        }
        guard windowSession.focusedPane != id else { return }
        windowSession.focusedPane = id
        // Whole window: the pane is there already; it takes the keyboard if the keyboard is in use.
        // A pane that is shown anew takes it when it attaches (`focusOnAttach`).
        if keyboardInUse, let bridge = bridges[id], bridge.view.window != nil { bridge.focusTerminal() }
    }

    private func toggleZoom(_ id: String) {
        guard let windowSession else { return }
        let before = modeRequest
        defer { immediate = modeRequest != before }
        if zoomedPane == id {
            zoomedPane = nil
        } else {
            zoomedPane = id
            windowSession.focusedPane = id
        }
    }

    /// The previous (−1) or next (+1) pane in single-pane mode; nothing past either end.
    private func step(_ delta: Int) {
        guard case .single(let current)? = windowSession?.mode, let index = allPanes.firstIndex(of: current)
        else { return }
        let next = index + delta
        guard allPanes.indices.contains(next) else { return }
        show(allPanes[next])
    }

    /// ⌘⌥ + arrow (claimed by the focused terminal while the tab has more than one pane, see
    /// `TrikeTerminalView.onPaneKey`): in the whole window, the nearest pane in that direction (by
    /// frame centres); one pane at a time, the previous or next.
    private func moveFocus(_ direction: PaneDirection) {
        guard let windowSession, let layout, let current = windowSession.focusedPane else { return }
        guard isWhole else {
            step(direction == .left || direction == .up ? -1 : 1)
            return
        }
        let frames = layout.frames(in: areaSize, divider: WindowLayout.divider)
        guard let from = frames[current] else { return }
        let origin = CGPoint(x: from.midX, y: from.midY)
        var best: (id: String, score: CGFloat)?
        for (id, frame) in frames where id != current {
            let dx = frame.midX - origin.x
            let dy = frame.midY - origin.y
            let (along, across): (CGFloat, CGFloat) =
                switch direction {
                case .left: (-dx, dy)
                case .right: (dx, dy)
                case .up: (-dy, dx)
                case .down: (dy, dx)
                }
            guard along > 1 else { continue }
            let score = along + 2 * abs(across)
            if best == nil || score < best!.score { best = (id, score) }
        }
        guard let target = best?.id else { return }
        windowSession.focusedPane = target
        bridges[target]?.focusTerminal()
    }

    /// The terminal has the software keyboard or a hardware one: a pane switch keeps typing.
    private var keyboardInUse: Bool {
        #if DEBUG
            // TRIKE_DEBUG_KEYBOARD: the focused pane takes the keyboard as the page opens.
            if DebugLaunch.current.keyboard { return true }
            // TRIKE_DEBUG_KEYBOARD=none: only the software keyboard, once shown, counts.
            if DebugLaunch.current.noKeyboard { return keyboard.up }
        #endif
        return keyboard.up || hardwareKeyboard.attached
    }

    /// The panes whose program works or waits for the user: their key bar's C-c is red (the bar
    /// shows for the pane with the keyboard, which is the page's focus).
    private var interruptiblePanes: Set<String> {
        Set(
            (window?.panes ?? []).filter { pane in
                pane.status.map { $0.state == .working || $0.state == .blocked } ?? false
            }.map(\.id))
    }

    // MARK: overlays and bottom controls

    @ViewBuilder private var banners: some View {
        VStack(spacing: Tokens.Space.s) {
            if let notice = model.blockedNotice {
                BlockedBanner(
                    notice: notice,
                    open: { model.openNotice(notice) },
                    dismiss: { withAnimation(.snappy) { model.dismissNotice(notice.id) } }
                )
                .transition(.move(edge: .top).combined(with: .opacity))
                .task(id: notice.id) {
                    try? await Task.sleep(for: .seconds(6))
                    guard !Task.isCancelled else { return }
                    withAnimation(.snappy) { model.dismissNotice(notice.id) }
                }
            }
            if let session = focusedSession {
                PaneBanners(session: session)
                    .id(ObjectIdentifier(session))
            }
        }
        .padding(.horizontal, Tokens.Space.l)
        .padding(.top, Tokens.Space.s)
        // The banner slides in when the live directory reports a block, outside any transaction.
        .animation(.snappy, value: model.blockedNotice?.id)
    }

    @ViewBuilder private var layoutHint: some View {
        if showingHint, let layout, !layout.tiledBlockIDs.isEmpty {
            LayoutHint(layout: layout, shown: focusedID)
                .padding(Tokens.Space.m)
                .transition(.opacity)
        }
    }

    // MARK: pinch

    /// A pinch's font size: from the size when it began, `size` as the fingers stand; `ended` once
    /// they lifted (the capsule fades a moment later).
    private struct Pinch: Equatable {
        let base: Int
        var size: Int
        var ended = false
    }

    /// The capsule over the panes while a pinch changes the font size.
    @ViewBuilder private var pinchCapsule: some View {
        if let pinch {
            HStack(spacing: Tokens.Space.s) {
                Image(systemName: "textformat.size")
                    .font(Tokens.Font.detail.weight(.semibold))
                    .foregroundStyle(Tokens.Palette.muted)
                Text("\(pinch.size) pt")
                    .font(Tokens.Font.group.monospacedDigit())
                    .foregroundStyle(Tokens.Palette.ink)
            }
            .padding(.horizontal, Tokens.Space.l)
            .frame(minHeight: Tokens.Size.touch)
            .floatingSurface(Capsule())
            .allowsHitTesting(false)
            .transition(.opacity.combined(with: .scale(scale: 0.9)))
            .task(id: pinch.ended) {
                guard pinch.ended else { return }
                try? await Task.sleep(for: Self.pinchCapsuleLinger)
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.2)) { self.pinch = nil }
            }
        }
    }

    /// How long the size stays on screen after the fingers lift.
    private static let pinchCapsuleLinger: Duration = .milliseconds(700)

    /// Follows a pinch on any pane: the size scales with the fingers (within the setting's range)
    /// and shows in the capsule; when they lift it becomes the font size of every terminal (one
    /// resize each, through the debounced sizes) and is saved. Nothing changes while they move.
    private func handlePinch(_ phase: PinchZoom.Phase) {
        switch phase {
        case .changed(let scale):
            let base = pinch.flatMap { $0.ended ? nil : $0.base } ?? model.appearance.fontSize
            let size = AppearanceSettings.clamped(Int((CGFloat(base) * scale).rounded()))
            if pinch == nil {
                withAnimation(.snappy) { pinch = Pinch(base: base, size: size) }
            } else {
                pinch = Pinch(base: base, size: size)
            }
        case .ended:
            guard var current = pinch, !current.ended else { return }
            current.ended = true
            pinch = current
            model.appearance.fontSize = current.size
        case .cancelled:
            withAnimation(.easeOut(duration: 0.2)) { pinch = nil }
        }
    }

    private var paneBarShown: Bool {
        guard let layout, let windowSession else { return false }
        switch windowSession.mode {
        case .single: return allPanes.count > 1
        case .whole: return !layout.floatingBlockIDs.isEmpty
        case .none: return false
        }
    }

    /// The dock shows while the software keyboard is down (its key bar has the same keys), and
    /// always with a hardware keyboard (which may lack Esc, and has no attach or image paste).
    private var dockShown: Bool {
        !composeOpen && (hardwareKeyboard.attached || !keyboard.up) && !shownPanes.isEmpty
    }

    /// Over the bottom of the panes, just above the dock, while the mic is held: it floats, so the
    /// panes keep their size.
    @ViewBuilder private var voiceOverlay: some View {
        if dockShown, voice.overlayShown {
            VoiceOverlay(voice: voice)
                .padding(.horizontal, Tokens.Space.l)
                .padding(.bottom, Tokens.Space.s)
                .transition(.opacity)
        }
    }

    /// Dictated text after the compose box's text (the mic is in the dock, which shows only while
    /// the box is closed); the box opens and takes the keyboard. Nothing is sent (the user checks
    /// it first).
    private func insertDictation(_ text: String) {
        composeText += Dictation.joining(text, after: composeText)
        composeFocused = true
        composeOpen = true
    }

    @ViewBuilder private var bottomControls: some View {
        let pills = uploadPills
        if paneBarShown || dockShown || !pills.isEmpty {
            VStack(spacing: Tokens.Space.s) {
                ForEach(pills) { upload in
                    UploadPill(
                        upload: upload,
                        cancel: { model.cancelUpload(upload.key) },
                        retry: { model.retryUpload(upload.key) },
                        dismiss: { model.dismissUpload(upload.key) }
                    )
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                if paneBarShown { paneBar }
                if dockShown { dockRow }
            }
            .animation(.snappy, value: pills)
            .padding(.horizontal, Tokens.Space.l)
            .padding(.vertical, Tokens.Space.s)
            .transition(.opacity)
        }
        if composeOpen {
            ComposeBar(
                text: $composeText, canSend: focusedSession?.state == .live, focused: $composeFocused,
                textHandle: composeHandle,
                onSend: { text, submit in
                    if let focusedID { clipboard.noteInput(pane: focusedID) }
                    return focusedSession?.sendText(text, submit: submit) ?? false
                },
                onClose: {
                    // Back to where ✎ was tapped: the terminal keyboard and key bar. Taking first
                    // responder before the box goes away swaps the keyboard instead of hiding it.
                    focusedBridge?.focusTerminal()
                    composeOpen = false
                },
                onAttach: { startAttach(for: nil) },
                onPasteImage: { pasteImage(into: nil) })
        }
    }

    /// The dock, with the ports chip beside it when the window's panes listen on ports (above it
    /// when both do not fit in a row).
    @ViewBuilder private var dockRow: some View {
        let dock = Dock(
            canSend: focusedSession?.state == .live,
            hardwareKeyboard: hardwareKeyboard.attached,
            voice: voiceShown ? voice : nil,
            showKeyboard: { focusedBridge?.focusTerminal() },
            sendEscape: { focusedBridge?.view.keyBarSend(.esc, held: nil) },
            sendReturn: { focusedBridge?.send([0x0D]) },
            compose: { composeOpen = true },
            attach: { startAttach(for: nil) },
            paste: {
                // The terminal view's own paste (as its edit menu and the key bar's do): Ghostty's
                // paste binding, with bracketed paste, paste protection, and copied files as paths.
                // It reads the pasteboard from code, so iOS may ask to Allow Paste; ⌘V on the
                // hardware keyboard is a system paste and never asks. An image alone on the
                // clipboard is uploaded instead (`TrikeTerminalView.keyBarPaste`).
                focusedBridge?.view.keyBarPaste()
            },
            dictated: insertDictation,
            voiceDenied: { showingVoiceDenied = true })
        let ports = forwardablePorts
        if ports.isEmpty {
            dock
        } else {
            let chip = portsChip(ports)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Tokens.Space.s) {
                    dock
                    chip
                }
                VStack(spacing: Tokens.Space.s) {
                    chip
                    dock
                }
            }
        }
    }

    // MARK: ports

    private func portsChip(_ ports: [ForwardablePort]) -> PortsChip {
        PortsChip(ports: ports) { port in
            model.openBrowser(port: port.port, targetHost: port.targetHost, sessionID: sessionID, on: host)
        }
    }

    /// The window's panes, whose listening ports are followed while the page shows them.
    private var paneIDs: [String] { window?.panes.map(\.id) ?? [] }

    /// The local listeners of the window's panes, one per port.
    private var forwardablePorts: [ForwardablePort] { host.forwardablePorts(of: paneIDs) }

    /// The link sheet chose Open via Port Forwarding: the link opens in the browser now that the
    /// sheet is gone (one sheet cannot show over another from here).
    private func openForwardLink() {
        guard let url = forwardLink else { return }
        forwardLink = nil
        model.openForwarded(url, sessionID: sessionID, on: host, known: forwardablePorts)
    }

    // MARK: uploads

    /// The uploads into this window's panes (they go on while another window is shown).
    private var uploadPills: [AppModel.Upload] {
        let panes = Set(allPanes)
        var pills = model.uploads.values
            .filter { $0.key.hostID == host.id && panes.contains($0.key.blockID) }
            .sorted { $0.key.blockID < $1.key.blockID }
        #if DEBUG
            if let fake = debugUpload { pills.append(fake) }
        #endif
        return pills
    }

    /// Opens the attach dialog for `blockID` (the pane whose key bar asked), else the focused pane.
    private func startAttach(for blockID: String?) {
        guard let target = blockID ?? focusedID else { return }
        attachTarget = target
        showingAttach = true
    }

    private func uploadToTarget(_ items: [UploadItem]) {
        guard let blockID = attachTarget else { return }
        model.upload(items, sessionID: sessionID, blockID: blockID, on: host)
    }

    /// The clipboard's image, uploaded into `blockID` (else the focused pane) as it is there.
    private func pasteImage(into blockID: String?) {
        guard let target = blockID ?? focusedID, let item = Attachments.pastedImage(at: Date()) else { return }
        let (kept, refusals) = Attachments.checkLimits([item])
        if let refusal = refusals.first { model.showToast(refusal) }
        model.upload(kept, sessionID: sessionID, blockID: target, on: host)
    }

    #if DEBUG
        /// `TRIKE_DEBUG_UPLOAD_PILL`: a fake upload into the focused pane, for screenshots.
        private var debugUpload: AppModel.Upload? {
            guard let state = DebugLaunch.current.uploadPill, let blockID = focusedID ?? allPanes.first else {
                return nil
            }
            let progress: UploadProgress
            switch state {
            case "sending": progress = .sending(index: 1, sent: 45, total: 100)
            case "sent": progress = .done
            case "failed": progress = .failed(FileTransfer.Reason.tooLarge)
            case "unconfirmed": progress = .unconfirmed(FileTransfer.Reason.notConfirmed)
            default: return nil
            }
            return AppModel.Upload(
                id: UUID(uuidString: "00000000-0000-0000-0000-000000000015")!,
                key: AppModel.UploadKey(hostID: host.id, blockID: "debug:\(blockID)"), sessionID: sessionID,
                names: ["IMG_20261213_101530.jpg", "notes.txt", "Pasted 2026-12-13 10.15.30.png"],
                progress: progress)
        }
    #endif

    private var paneBar: some View {
        let summaries = Dictionary((window?.panes ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let chips = allPanes.map { id in
            PaneBar.Chip(id: id, program: summaries[id]?.program, status: summaries[id]?.status)
        }
        return PaneBar(
            chips: chips, shown: focusedID, zoomed: zoomedPane, select: show, toggleZoom: toggleZoom,
            split: { split(.horizontal) }, canSplit: host.splittingIn == nil)
    }

    // MARK: shortcuts

    /// The page's hardware keyboard shortcuts, listed in the ⌘-hold overlay: ⌘T, ⌘W
    /// (the focused pane), ⌘⇧W (the tab), ⌘D / ⌘⇧D (split right / down), ⌘[ / ⌘], ⌘1…⌘9 (named
    /// after the tabs). While the terminal has the keyboard these buttons never see the keys: it
    /// hands them to `runShortcut(_:)` itself (`TrikeTerminalView.onAppKey`).
    @ViewBuilder private var shortcuts: some View {
        let tabs = host.windows(in: sessionID)
        Group {
            if session != nil {
                Button("New Tab") { _ = runShortcut(.newTab) }
                    .keyboardShortcut("t", modifiers: .command)
            }
            if window != nil {
                Button("Close Pane") { _ = runShortcut(.closePane) }
                    .keyboardShortcut("w", modifiers: .command)
                Button("Close Tab") { _ = runShortcut(.closeTab) }
                    .keyboardShortcut("w", modifiers: [.command, .shift])
            }
            if window != nil, focusedSummary != nil {
                Button("Split Right") { _ = runShortcut(.splitRight) }
                    .keyboardShortcut("d", modifiers: .command)
                Button("Split Down") { _ = runShortcut(.splitDown) }
                    .keyboardShortcut("d", modifiers: [.command, .shift])
            }
            if tabs.count > 1 {
                Button("Previous Tab") { _ = runShortcut(.previousTab) }
                    .keyboardShortcut("[", modifiers: .command)
                Button("Next Tab") { _ = runShortcut(.nextTab) }
                    .keyboardShortcut("]", modifiers: .command)
            }
            ForEach(Array(tabs.prefix(9).enumerated()), id: \.element.id) { index, tab in
                Button(tab.displayName ?? String(localized: "Tab \(index + 1)")) { _ = runShortcut(.tab(index + 1)) }
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
            }
        }
        .opacity(0)
        .accessibilityHidden(true)
    }

    /// Runs a shortcut, once per press (`AppModel.handleShortcut`); false when it does not apply
    /// now (the terminal then types the key). Not while something is presented over the page (a
    /// dialog could not show over it).
    private func runShortcut(_ key: AppKey) -> Bool {
        model.handleShortcut(key) { applyShortcut(key) }
    }

    private func applyShortcut(_ key: AppKey) -> Bool {
        if key == .palette { return model.togglePalette() }
        guard !AppModel.isPresenting else { return false }
        let tabs = host.windows(in: sessionID)
        switch key {
        case .palette:
            return false
        case .newTab:
            guard session != nil, host.creatingIn == nil else { return false }
            Task { await model.newWindow(in: sessionID, on: host) }
        case .closePane:
            // As the ⋯ menu's Close Pane; a tab's only pane closes the tab (its Close Tab).
            guard let window else { return false }
            if window.panes.count > 1 {
                guard let pane = focusedSummary else { return false }
                actions.closing = HostBlock(host: host, block: pane)
            } else {
                actions.closingWindow = HostWindow(host: host, window: window)
            }
        case .closeTab:
            guard let window else { return false }
            actions.closingWindow = HostWindow(host: host, window: window)
        case .splitRight, .splitDown:
            guard window != nil, focusedSummary != nil else { return false }
            // A split under way takes the press too (one at a time).
            if host.splittingIn == nil { split(key == .splitRight ? .horizontal : .vertical) }
        case .previousTab, .nextTab:
            guard tabs.count > 1, let index = tabs.firstIndex(where: { $0.id == windowID }) else { return false }
            let next = (index + (key == .nextTab ? 1 : -1) + tabs.count) % tabs.count
            model.select(tabs[next], on: host)
        case .tab(let number):
            guard tabs.indices.contains(number - 1) else { return false }
            model.select(tabs[number - 1], on: host)  // the current tab: looked at (its unread dot goes)
        }
        return true
    }

    // MARK: lifecycle

    private func open() {
        voiceShown = KeyBarConfig.load(from: UserDefaults.standard).voice
        guard windowSession == nil, !noServer else { return }
        bridges.configure = { blockID, bridge in configure(bridge, for: blockID) }
        guard let session = model.openWindowSession(sessionID: sessionID, windowID: windowID, on: host, bridges: bridges)
        else {
            noServer = true
            return
        }
        session.focusedPane = window?.focusedBlockID
        windowSession = session
        #if DEBUG
            if DebugLaunch.current.compose { composeOpen = true }
            if let state = DebugLaunch.current.voice { voice.showDebugState(state) }
            // `TRIKE_DEBUG_APPEARANCE=pinch=<size>`: the pinch capsule as if the fingers were there.
            if let size = DebugLaunch.current.appearancePinch {
                pinch = Pinch(base: model.appearance.fontSize, size: AppearanceSettings.clamped(size))
            }
            // `TRIKE_DEBUG_PATH_TAP=<row>,<col>`: the focused pane is tapped at that cell.
            if let cell = DebugLaunch.current.pathTap {
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(5))
                    focusedBridge?.debugTap(row: cell.row, column: cell.column)
                }
            }
            // `TRIKE_DEBUG_CLIPBOARD=paste`: the focused pane pastes two lines through paste protection.
            if DebugLaunch.current.clipboardPaste {
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(5))
                    focusedBridge?.debugPasteWithProtection("echo one\necho two\n")
                }
            }
        #endif
    }

    /// A new pane's bridge: ✎ opens the compose box, a touch moves the page's focus to it, a swipe
    /// switches panes, and it takes the keyboard when it attaches if it has the focus and the
    /// keyboard is in use.
    private func configure(_ bridge: GhosttyBridge, for blockID: String) {
        let handle = composeHandle
        // ✎ opens the box, or focuses it again when it is open (the key bar only shows while the
        // terminal, not the box, has the keyboard): directly, so a stale `composeFocused` (a focus
        // that failed) cannot swallow it.
        bridge.onToggleCompose = {
            if composeOpen {
                composeFocused = true
                handle.focus()
            } else {
                composeOpen = true
            }
        }
        bridge.onActivate = {
            guard let windowSession, windowSession.panes[blockID] != nil, windowSession.focusedPane != blockID
            else { return }
            windowSession.focusedPane = blockID
        }
        bridge.onSwipe = { delta in step(delta) }
        bridge.onPinch = { phase in handlePinch(phase) }
        bridge.onOpenURL = { text, kind in
            let tapped = TerminalLink(text, kind: kind)
            if let path = tapped.path {
                openPath(path, in: blockID, otherwise: tapped)
            } else {
                link = tapped
            }
        }
        bridge.onPathTap = { candidate in openPath(candidate, in: blockID, otherwise: nil) }
        bridge.onClipboardQuestion = { question in askClipboard(question, pane: blockID) }
        bridge.onInput = { clipboard.noteInput(pane: blockID) }
        bridge.view.onAttach = { startAttach(for: blockID) }
        bridge.view.onPasteImage = { pasteImage(into: blockID) }
        bridge.view.onPaneKey = { direction in moveFocus(direction) }
        bridge.view.onAppKey = { key in runShortcut(key) }
        bridge.view.claimsPaneKeys = allPanes.count > 1
        bridge.view.interruptible = interruptiblePanes.contains(blockID)
        bridge.view.focusOnAttach = blockID == windowSession?.focusedPane && keyboardInUse
    }

    /// A path tapped in a pane, or a file link: checked on the Mac with one `list_dir`
    /// of the path itself, at most `PathTap.verifyLimit` (a relative path or `~` resolves as the
    /// pane's foreground program would). A folder opens in the file browser there; a file in Quick
    /// Look, through the browser's download (and its large-file question), titled with the path as
    /// printed and its line. Missing, refused or no answer in time: nothing, as the tap was the
    /// terminal's anyway; a link shows its sheet instead. A tap while one is checked is dropped,
    /// and nothing opens over something presented meanwhile.
    private func openPath(_ candidate: PathCandidate, in blockID: String, otherwise fallback: TerminalLink?) {
        guard pathCheck == nil else { return }
        let host = host
        let sessionID = sessionID
        pathCheck = Task {
            let found = await PathTap.verify(candidate.path, within: PathTap.verifyLimit) { path in
                let (control, _) = try await host.uploadRoute(sessionID: sessionID)
                return try await FileTransfer.list(
                    path: path, files: false, limit: 1, sessionID: sessionID, blockID: blockID, control: control)
            }
            guard !Task.isCancelled else { return }
            pathCheck = nil
            let kind: String =
                switch found {
                case .directory: "a folder"
                case .file: "a file"
                case nil: "nothing"
                }
            TrikeLog.log("terminal", "tapped path checked: \(kind)")
            guard windowSession?.panes[blockID] != nil, model.browsingFiles == nil, !AppModel.isPresenting else {
                return
            }
            switch found {
            case .directory(let path):
                model.browsingFiles = AppModel.FilesTarget(
                    hostID: host.id, sessionID: sessionID, blockID: blockID, start: .folder(path))
            case .file(let path):
                model.browsingFiles = AppModel.FilesTarget(
                    hostID: host.id, sessionID: sessionID, blockID: blockID,
                    start: .file(path: path, title: candidate.path, line: candidate.line))
            case nil:
                if let fallback { link = fallback }
            }
        }
    }

    /// A pane's clipboard question, with the pane as it is now (its title, its place in a split)
    /// and its foreground program asked of the Mac (at most `programLookup`).
    private func askClipboard(_ question: ClipboardQuestion, pane: String) {
        let summary = window?.panes.first { $0.id == pane }
        let title = [summary?.title, summary?.label]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        let shown = Set(allPanes)
        let panes = (layout?.visualOrder ?? []).filter(shown.contains)
        let position = panes.count > 1 ? panes.firstIndex(of: pane).map { (index: $0 + 1, count: panes.count) } : nil
        let host = host
        let sessionID = sessionID
        clipboard.ask(question, pane: pane, place: ClipboardPanePlace(title: title, position: position)) {
            await host.foregroundProgram(sessionID: sessionID, blockID: pane, within: Self.programLookup)
        }
    }

    /// How long a clipboard read waits for its program's name before asking without it.
    private static let programLookup: Duration = .milliseconds(500)

    private func close() {
        voice.cancel()
        if let notice = model.blockedNotice, notice.hostID == host.id, host.block(notice.blockID)?.windowID == windowID {
            model.dismissNotice()
        }
        // The bridges' callbacks hold the page's state, which holds the bridges: let go of them
        // (the sessions still giving their blocks back keep their own).
        bridges.configure = nil
        // Bridges still giving their blocks back refuse reads from now on.
        for bridge in bridges.byPane.values {
            bridge.onClipboardQuestion = nil
            bridge.onInput = nil
        }
        bridges.prune(keeping: [])
        clipboard.keepOnly([])
        pathCheck?.cancel()
        pathCheck = nil
        host.stopWatchingPorts(owner: windowID)
        appliedLayout = nil
        zoomedPane = nil
        guard let windowSession else { return }
        self.windowSession = nil
        model.closeWindowSession(windowSession)
    }

    /// What VoiceOver calls a pane: its program, and whether the Mac holds it.
    private func paneLabel(_ id: String, session: BlockSession) -> String {
        let program = window?.panes.first { $0.id == id }?.program?.name ?? ""
        let name = program.isEmpty ? String(localized: "Shell") : program
        return session.takenOver ? String(localized: "\(name), in use on the Mac") : name
    }

    /// Dark paper wants light text and controls, and the other way round.
    private static func scheme(for color: UIColor?) -> ColorScheme {
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        guard let color, color.getRed(&red, green: &green, blue: &blue, alpha: &alpha) else { return .dark }
        return 0.2126 * red + 0.7152 * green + 0.0722 * blue < 0.5 ? .dark : .light
    }
}

/// Another block started waiting for the user: tap to open its tab, swipe up to dismiss.
private struct BlockedBanner: View {
    let notice: AppModel.BlockedNotice
    let open: () -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: Tokens.Space.m) {
            Image(systemName: "exclamationmark.bubble.fill")
                .font(Tokens.Font.body)
                .foregroundStyle(Tokens.Palette.amber)
            VStack(alignment: .leading, spacing: 0) {
                // "work · Claude Code — Waiting for permission": the names give way first.
                HStack(spacing: 0) {
                    Text(notice.place)
                        .lineLimit(1)
                    Text(verbatim: " — ")
                    Text(notice.waiting)
                        .lineLimit(1)
                        .layoutPriority(1)
                }
                .font(Tokens.Font.detail.weight(.semibold))
                .foregroundStyle(Tokens.Palette.ink)
                if let detail = notice.detail {
                    Text(detail)
                        .font(Tokens.Font.detail)
                        .foregroundStyle(Tokens.Palette.muted)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(Tokens.Font.detail.weight(.semibold))
                .foregroundStyle(Tokens.Palette.muted)
        }
        .padding(.horizontal, Tokens.Space.l)
        .padding(.vertical, Tokens.Space.s)
        .frame(maxWidth: .infinity, minHeight: Tokens.Size.capsule)
        .floatingSurface(RoundedRectangle(cornerRadius: Tokens.Radius.sheet, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: Tokens.Radius.sheet, style: .continuous))
        .onTapGesture(perform: open)
        .gesture(
            DragGesture(minimumDistance: 10).onEnded { value in
                if value.translation.height < -20 { dismiss() }
            }
        )
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { open() }
        .accessibilityAction(named: Text("Dismiss")) { dismiss() }
    }
}
