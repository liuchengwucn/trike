import SwiftUI
import TrikeSession

/// The tab grid, opened from the terminal page's title block: a full-height sheet on
/// iPhone, a popover on iPad. On top, every connected host's sessions as capsules (the host's name
/// above its group), the shown one highlighted; under them the shown session's tabs as text cards,
/// paged by session (swipe sideways for the next one). A card names the tab, its working directory,
/// one line per pane (program and status) and what a waiting pane waits for; the current tab is
/// outlined, an unread one has a dot, and the last card makes a new tab. Tap opens a tab; long
/// press renames, marks unread, moves or closes it. Text, not screenshots: a tab never opened shows as well as any other.
struct TabGrid: View {
    /// The tab the terminal page shows.
    let current: AppModel.Selection
    /// Shown as a popover (iPad): sized by `Tokens.Size.popover…`, without a Done button.
    let inPopover: Bool

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var shown: SessionKey
    @State private var actions = BlockActionTargets()

    /// A session on a host (session IDs can repeat across hosts).
    struct SessionKey: Hashable {
        let hostID: UUID
        let sessionID: String
    }

    init(current: AppModel.Selection, inPopover: Bool) {
        self.current = current
        self.inPopover = inPopover
        _shown = State(initialValue: SessionKey(hostID: current.hostID, sessionID: current.sessionID))
    }

    /// The connected hosts that have sessions, in the list's order (a disconnected host's tabs
    /// cannot be opened without connecting it).
    private var hosts: [HostModel] {
        model.hosts.filter { $0.host.monitored && !$0.sessions.isEmpty }
    }

    /// The current tab's session.
    private var currentKey: SessionKey { SessionKey(hostID: current.hostID, sessionID: current.sessionID) }

    /// The listed sessions, in strip order.
    private var listed: [SessionKey] {
        hosts.flatMap { host in host.sessions.map { SessionKey(hostID: host.id, sessionID: $0.id) } }
    }

    /// Every page: the listed sessions, and the current one even before the lists show it.
    private var pages: [SessionKey] {
        var keys = listed
        if !keys.contains(shown), shown == currentKey { keys.insert(shown, at: 0) }
        return keys
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            strip
            TabView(selection: $shown) {
                ForEach(pages, id: \.self) { key in
                    SessionGrid(
                        host: model.host(key.hostID), sessionID: key.sessionID, current: current, actions: $actions,
                        open: open
                    )
                    .tag(key)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
        }
        // The shown session ended (or its host went): back to the current one, else the first.
        .onChange(of: listed) { _, keys in
            guard !keys.contains(shown), let next = keys.contains(currentKey) ? currentKey : keys.first else { return }
            withAnimation(.snappy) { shown = next }
        }
        .background(Tokens.Palette.page)
        .frame(
            idealWidth: inPopover ? Tokens.Size.popoverWidth : nil,
            idealHeight: inPopover ? Tokens.Size.popoverHeight : nil
        )
        .blockActionDialogs($actions)
        .presentationDetents([.large])
        .presentationDragIndicator(.hidden)
        .presentationBackground(Tokens.Palette.page)
    }

    private var header: some View {
        HStack(spacing: Tokens.Space.m) {
            Text("Tabs")
                .font(Tokens.Font.title)
                .foregroundStyle(Tokens.Palette.ink)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            if !inPopover {
                Button {
                    dismiss()
                } label: {
                    Text("Done")
                        .font(Tokens.Font.body.weight(.semibold))
                        .foregroundStyle(Tokens.Palette.accent)
                        .frame(minWidth: Tokens.Size.touch, minHeight: Tokens.Size.touch)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, Tokens.Space.l)
        .padding(.top, Tokens.Space.m)
        .frame(minHeight: Tokens.Size.touch)
    }

    /// The sessions of every connected host, side by side; the host's name above its group.
    private var strip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .bottom, spacing: Tokens.Space.xl) {
                    ForEach(hosts) { host in
                        VStack(alignment: .leading, spacing: 0) {
                            Text(host.host.name)
                                .font(Tokens.Font.detail)
                                .foregroundStyle(Tokens.Palette.muted)
                                .lineLimit(1)
                                .padding(.leading, Tokens.Space.xs)
                            HStack(spacing: Tokens.Space.s) {
                                ForEach(host.sessions) { session in
                                    let key = SessionKey(hostID: host.id, sessionID: session.id)
                                    SessionCapsule(session: session, selected: key == shown) {
                                        withAnimation(.snappy) { shown = key }
                                    }
                                    .id(key)
                                }
                            }
                        }
                        .accessibilityElement(children: .contain)
                        .accessibilityLabel(Text(host.host.name))
                    }
                }
                .padding(.horizontal, Tokens.Space.l)
                .padding(.bottom, Tokens.Space.s)
            }
            .onAppear { proxy.scrollTo(shown, anchor: .center) }
            .onChange(of: shown) { _, key in
                withAnimation(.snappy) { proxy.scrollTo(key, anchor: .center) }
            }
        }
    }

    /// Opens `window` (the page shows it) and closes the grid; the current tab only closes it (and
    /// counts as looked at: its unread dot goes).
    private func open(_ window: WindowSummary, on host: HostModel) {
        dismiss()
        guard host.id != current.hostID || window.id != current.windowID else {
            model.select(window, on: host)
            return
        }
        // The iPad sidebar shows the selection.
        model.setCollapsed(window.sessionID, on: host, false)
        model.select(window, on: host)
    }
}

/// A session in the grid's strip: its name, with the `StatusMark` of its most urgent pane (a solid
/// amber dot waiting, red failed, a hollow accent ring working). The shown one sits on `keyOn` in
/// `accent`.
private struct SessionCapsule: View {
    let session: SessionSummary
    let selected: Bool
    let select: () -> Void

    var body: some View {
        Button(action: select) {
            HStack(spacing: Tokens.Space.s) {
                Text(name)
                    .font(Tokens.Font.group)
                    .foregroundStyle(selected ? Tokens.Palette.accent : Tokens.Palette.ink)
                    .lineLimit(1)
                StatusMark(session.counts)
            }
            .padding(.horizontal, Tokens.Space.m)
            .padding(.vertical, Tokens.Space.s)
            .background(Capsule().fill(selected ? Tokens.Palette.keyOn : Tokens.Palette.key))
            .frame(minHeight: Tokens.Size.touch)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityValue(Text(state))
    }

    private var name: String {
        session.label.isEmpty ? String(localized: "Session") : session.label
    }

    /// What the dot says, spoken: the most urgent state among the session's panes; empty when idle.
    private var state: String {
        if session.counts.blocked > 0 { return String(localized: "Waiting") }
        if session.counts.error > 0 { return String(localized: "Error") }
        if session.counts.working > 0 { return String(localized: "Working") }
        return ""
    }
}

/// One session's tabs as cards, and the New Tab card last.
private struct SessionGrid: View {
    let host: HostModel?
    let sessionID: String
    let current: AppModel.Selection
    @Binding var actions: BlockActionTargets
    let open: (WindowSummary, HostModel) -> Void
    @Environment(AppModel.self) private var model
    /// VoiceOver's Tabs rotor jumps between the cards.
    @Namespace private var rotor

    var body: some View {
        ScrollView {
            if let host {
                let windows = host.windows(in: sessionID)
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: Tokens.Size.tabCard), spacing: Tokens.Space.m)],
                    spacing: Tokens.Space.m
                ) {
                    ForEach(Array(windows.enumerated()), id: \.element.id) { index, window in
                        card(window, on: host, index: index, count: windows.count)
                    }
                    // Not in a session that has ended (or is not listed yet).
                    let listed = host.sessions.contains { $0.id == sessionID }
                    NewTabCard(creating: host.creatingIn == sessionID, enabled: listed && host.creatingIn == nil) {
                        Task { await model.newWindow(in: sessionID, on: host) }
                    }
                }
                .padding(.horizontal, Tokens.Space.l)
                .padding(.vertical, Tokens.Space.s)
                .accessibilityRotor(Text("Tabs")) {
                    ForEach(windows) { window in
                        AccessibilityRotorEntry(
                            Text(window.displayName ?? String(localized: "Tab")), id: window.id, in: rotor)
                    }
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private func card(_ window: WindowSummary, on host: HostModel, index: Int, count: Int) -> some View {
        let isCurrent = host.id == current.hostID && window.id == current.windowID
        return Button {
            open(window, host)
        } label: {
            TabCard(window: window, current: isCurrent, unread: model.isUnread(window, on: host))
        }
        // Plain dims the card while pressed.
        .buttonStyle(.plain)
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: Tokens.Radius.card, style: .continuous))
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
        .accessibilityRotorEntry(id: window.id, in: rotor)
        .contextMenu {
            Button {
                actions.renamingWindow = HostWindow(host: host, window: window)
            } label: {
                Label("Rename", systemImage: "pencil")
            }
            UnreadToggleButton(host: host, window: window)
            Button {
                Task { await host.moveWindow(window, by: -1) }
            } label: {
                Label("Move Left", systemImage: "arrow.left")
            }
            .disabled(index == 0)
            Button {
                Task { await host.moveWindow(window, by: 1) }
            } label: {
                Label("Move Right", systemImage: "arrow.right")
            }
            .disabled(index >= count - 1)
            Divider()
            Button(role: .destructive) {
                actions.closingWindow = HostWindow(host: host, window: window)
            } label: {
                Label("Close Tab", systemImage: "xmark")
            }
        }
    }
}

/// A tab as text: its program tile and name (and the unread dot), the working directory's last two
/// folders, one line per pane (program and status), and what a waiting pane waits for.
private struct TabCard: View {
    let window: WindowSummary
    let current: Bool
    let unread: Bool

    var body: some View {
        let pane = window.focusedPane
        VStack(alignment: .leading, spacing: Tokens.Space.s) {
            HStack(spacing: Tokens.Space.s) {
                ProgramTile(
                    kind: pane?.program?.kind ?? .shell, name: pane?.program?.name ?? "", status: window.status,
                    size: Tokens.Size.smallTile, speaksStatus: false)
                Text(window.displayName ?? String(localized: "Tab"))
                    .font(Tokens.Font.body.weight(.semibold))
                    .foregroundStyle(Tokens.Palette.ink)
                    .lineLimit(1)
                if unread {
                    Spacer(minLength: 0)
                    Circle()
                        .fill(Tokens.Palette.accent)
                        .frame(width: Tokens.Size.dot, height: Tokens.Size.dot)
                        .accessibilityLabel(Text("Unread"))
                }
            }
            if let path = Self.lastFolders(pane?.pwd) {
                Text(verbatim: path)
                    .font(Tokens.Font.mono)
                    .foregroundStyle(Tokens.Palette.muted)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            VStack(alignment: .leading, spacing: Tokens.Space.xs) {
                ForEach(window.panes) { pane in
                    PaneLine(pane: pane)
                }
            }
            if let waiting {
                Text(waiting)
                    .font(Tokens.Font.detail)
                    .foregroundStyle(Tokens.Palette.amber)
                    .lineLimit(2)
            }
        }
        .padding(Tokens.Space.m)
        .frame(maxWidth: .infinity, minHeight: Tokens.Size.tabCardHeight, alignment: .topLeading)
        .background(Tokens.Palette.surface, in: RoundedRectangle(cornerRadius: Tokens.Radius.card, style: .continuous))
        .overlay {
            if current {
                RoundedRectangle(cornerRadius: Tokens.Radius.card, style: .continuous)
                    .strokeBorder(Tokens.Palette.accent, lineWidth: Tokens.Size.currentOutline)
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// "Waiting: Allow Bash?" for the first pane that waits for the user ("Waiting for permission"
    /// when it does not say what for); nil when none does.
    private var waiting: String? {
        guard let status = window.panes.lazy.compactMap(\.status).first(where: { $0.state == .blocked }) else {
            return nil
        }
        guard let text = status.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            return status.waitingLabel
        }
        return String(localized: "Waiting: \(text)")
    }

    /// The working directory's last two folders (`~/code/trike/App` → `trike/App`), with the home
    /// folder as `~`.
    static func lastFolders(_ pwd: String?) -> String? {
        guard let path = WindowRow.shortPath(pwd) else { return nil }
        let parts = path.split(separator: "/")
        guard parts.count > 2 else { return path }
        return parts.suffix(2).joined(separator: "/")
    }
}

/// A pane in a tab card: a small program tile, the program's name, and its state in a word or two
/// (amber while it waits, red after an error).
private struct PaneLine: View {
    let pane: BlockSummary

    var body: some View {
        HStack(spacing: Tokens.Space.s) {
            // No badge at this size: the state is written beside it.
            ProgramTile(
                kind: pane.program?.kind ?? .shell, name: pane.program?.name ?? "", status: nil,
                size: Tokens.Size.paneTile, speaksStatus: false)
            Text(name)
                .font(Tokens.Font.detail)
                .foregroundStyle(Tokens.Palette.ink)
                .lineLimit(1)
            Spacer(minLength: Tokens.Space.xs)
            if let state = pane.status?.stateLabel {
                Text(state)
                    .font(Tokens.Font.detail)
                    .foregroundStyle(color)
                    .lineLimit(1)
                    .layoutPriority(-1)
            }
        }
    }

    private var name: String {
        if let program = pane.program?.name, !program.isEmpty { return program }
        return String(localized: "Shell")
    }

    private var color: Color {
        switch pane.status?.state {
        case .blocked?: Tokens.Palette.amber
        case .error?: Tokens.Palette.danger
        default: Tokens.Palette.muted
        }
    }
}

/// The last card: a new tab with a shell in the shown session (a spinner while it is made).
private struct NewTabCard: View {
    let creating: Bool
    let enabled: Bool
    let create: () -> Void

    var body: some View {
        Button(action: create) {
            VStack(spacing: Tokens.Space.s) {
                if creating {
                    ProgressView()
                } else {
                    Image(systemName: "plus")
                        .font(Tokens.Font.title)
                }
                Text("New Tab")
                    .font(Tokens.Font.group)
            }
            .foregroundStyle(enabled || creating ? Tokens.Palette.accent : Tokens.Palette.muted)
            .frame(maxWidth: .infinity, minHeight: Tokens.Size.tabCardHeight)
            .background(
                Tokens.Palette.surface, in: RoundedRectangle(cornerRadius: Tokens.Radius.card, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }
}
