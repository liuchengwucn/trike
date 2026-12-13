import SwiftUI
import TrikeSession

/// What a palette result does. The root runs it once the palette's sheet is gone, so a sheet or an
/// alert it opens can show.
enum PaletteAction {
    case openWindow(HostModel, WindowSummary)
    /// A session: its first tab.
    case openSession(HostModel, String)
    /// A host: the list, with the host unfolded.
    case showHost(HostModel)
    case newSession(HostModel)
    /// These act on the open tab (Files: its focused pane's machine, from its directory).
    case newTab, renameTab, markUnread, markRead, files
    case activity, networkDiagnostics, settings, addHost
}

/// The command palette: a search field, focused at once, over two groups of results.
/// Go To: tabs, sessions and hosts, fuzzy-matched on their names, titles, working directories and
/// programs. Actions: New Session (on each connected host), New Tab, Rename Tab, Mark as Unread,
/// Files (on the open tab, hidden when none is open), Activity, Network Diagnostics, Settings, Add Host.
/// Return runs the selected result (the first, until ↑ / ↓ on a hardware keyboard move it).
struct CommandPalette: View {
    let choose: (PaletteAction) -> Void

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var selected = 0
    @FocusState private var fieldFocused: Bool
    @State private var hardwareKeyboard = HardwareKeyboard()

    /// How many tabs Go To lists before anything is typed (the open session's first), so the
    /// actions show above the keyboard too.
    private static let idleWindowLimit = 6

    /// One result.
    struct Result: Identifiable {
        enum Icon {
            case program(ProgramIdentity?, BlockStatus?)
            case symbol(String)
        }

        let id: String
        let title: String
        let subtitle: String?
        let icon: Icon
        /// The keyboard shortcut that does the same ("⌘T").
        var shortcut: String?
        var unread = false
        let action: PaletteAction
        /// What the query is matched against: the title first, then the rest (weighed less).
        let names: [String]
        var score: Double = 0
    }

    var body: some View {
        let groups = groups
        let flat = groups.flatMap(\.results)
        VStack(spacing: 0) {
            searchBar(flat)
            if flat.isEmpty {
                ContentUnavailableView.search(text: query)
                    .frame(maxHeight: .infinity)
            } else {
                list(groups, flat: flat)
            }
        }
        .background(Tokens.Palette.page)
        .presentationDetents([.large])
        .presentationDragIndicator(.hidden)
        .presentationBackground(Tokens.Palette.page)
        .onAppear { fieldFocused = true }
        .onChange(of: query) { selected = 0 }
    }

    private func searchBar(_ flat: [Result]) -> some View {
        HStack(spacing: Tokens.Space.m) {
            HStack(spacing: Tokens.Space.s) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(Tokens.Palette.muted)
                    .accessibilityHidden(true)
                TextField("Search tabs and actions", text: $query)
                    .font(Tokens.Font.body)
                    .foregroundStyle(Tokens.Palette.ink)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.go)
                    .focused($fieldFocused)
                    .onSubmit { run(flat) }
                    .onKeyPress(.downArrow) {
                        move(1, count: flat.count)
                        return .handled
                    }
                    .onKeyPress(.upArrow) {
                        move(-1, count: flat.count)
                        return .handled
                    }
                    .onKeyPress(.escape) {
                        dismiss()
                        return .handled
                    }
                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(Tokens.Palette.muted)
                            .frame(minWidth: Tokens.Size.touch, minHeight: Tokens.Size.touch)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("Clear"))
                }
            }
            .padding(.leading, Tokens.Space.m)
            .frame(minHeight: Tokens.Size.touch)
            .background(
                Tokens.Palette.key, in: RoundedRectangle(cornerRadius: Tokens.Radius.card, style: .continuous))
            Button {
                dismiss()
            } label: {
                Text("Cancel")
                    .font(Tokens.Font.body)
                    .foregroundStyle(Tokens.Palette.accent)
                    .frame(minHeight: Tokens.Size.touch)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, Tokens.Space.l)
        .padding(.top, Tokens.Space.l)
        .padding(.bottom, Tokens.Space.s)
    }

    private func list(_ groups: [(title: LocalizedStringKey, results: [Result])], flat: [Result]) -> some View {
        // The row Return runs is marked once it means something: with a query, or with a hardware
        // keyboard (whose arrows move it).
        let marked = !query.isEmpty || hardwareKeyboard.attached
        let selectedID = marked && flat.indices.contains(selected) ? flat[selected].id : nil
        return ScrollViewReader { proxy in
            List {
                ForEach(Array(groups.enumerated()), id: \.offset) { _, group in
                    Section {
                        ForEach(group.results) { result in
                            Button {
                                finish(result.action)
                            } label: {
                                PaletteRow(result: result, background: background(result.id == selectedID))
                            }
                            .buttonStyle(.plain)
                            .id(result.id)
                            .listRowBackground(background(result.id == selectedID))
                        }
                    } header: {
                        Text(group.title)
                            .font(Tokens.Font.group)
                            .foregroundStyle(Tokens.Palette.muted)
                            .textCase(nil)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .listSectionSpacing(.compact)
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.immediately)
            .environment(\.defaultMinListRowHeight, Tokens.Size.row)
            .onChange(of: selected) { _, index in
                guard flat.indices.contains(index) else { return }
                withAnimation(.snappy) { proxy.scrollTo(flat[index].id) }
            }
        }
    }

    /// The selected row (what Return runs) sits on `keyOn`.
    private func background(_ selected: Bool) -> Color {
        selected ? Tokens.Palette.keyOn : Tokens.Palette.surface
    }

    private func move(_ delta: Int, count: Int) {
        guard count > 0 else { return }
        selected = min(max(selected + delta, 0), count - 1)
    }

    /// Return: the selected result.
    private func run(_ flat: [Result]) {
        guard flat.indices.contains(selected) else { return }
        finish(flat[selected].action)
    }

    private func finish(_ action: PaletteAction) {
        choose(action)
        dismiss()
    }

    // MARK: results

    private var groups: [(title: LocalizedStringKey, results: [Result])] {
        let needle = Self.normalized(query)
        var goTo = goToResults(searching: !needle.isEmpty)
        var actions = actionResults
        if needle.isEmpty {
            goTo = Array(goTo.prefix(Self.idleWindowLimit))
        } else {
            goTo = Self.ranked(goTo, by: needle)
            actions = Self.ranked(actions, by: needle)
        }
        var groups: [(title: LocalizedStringKey, results: [Result])] = []
        if !goTo.isEmpty { groups.append(("Go To", goTo)) }
        if !actions.isEmpty { groups.append(("Actions", actions)) }
        return groups
    }

    /// The tabs of every connected host (the open session's first), and, while searching, the
    /// sessions and the hosts.
    private func goToResults(searching: Bool) -> [Result] {
        var currentTabs: [Result] = []
        var otherTabs: [Result] = []
        var sessions: [Result] = []
        var hosts: [Result] = []
        let current = model.selection
        for host in model.hosts {
            let hostName = host.host.name
            if searching {
                hosts.append(
                    Result(
                        id: "host/\(host.id)", title: hostName, subtitle: HostStateText.text(host.connectionState),
                        icon: .symbol("desktopcomputer"), action: .showHost(host), names: [hostName]))
            }
            // A disconnected host's tabs cannot open without connecting it.
            guard host.host.monitored else { continue }
            for session in host.sessions {
                let sessionName = session.label.isEmpty ? String(localized: "Session") : session.label
                let tabs = host.windows(in: session.id)
                if searching, !tabs.isEmpty {
                    sessions.append(
                        Result(
                            id: "session/\(host.id)/\(session.id)", title: sessionName,
                            subtitle: "\(hostName) · \(String(localized: "\(tabs.count) tabs"))",
                            icon: .symbol("rectangle.stack"), action: .openSession(host, session.id),
                            names: [sessionName]))
                }
                for window in tabs {
                    let pane = window.focusedPane
                    var names = [window.displayName ?? String(localized: "Tab")]
                    for pane in window.panes {
                        names += [pane.title, pane.pwd, pane.program?.name].compactMap { $0 }
                    }
                    names.append(sessionName)
                    let result = Result(
                        id: "window/\(host.id)/\(session.id)/\(window.id)", title: names[0],
                        subtitle: "\(sessionName) · \(hostName)", icon: .program(pane?.program, window.status),
                        unread: model.isUnread(window, on: host), action: .openWindow(host, window), names: names)
                    if current?.hostID == host.id, current?.sessionID == session.id {
                        if current?.windowID != window.id { currentTabs.append(result) }  // not the open one
                    } else {
                        otherTabs.append(result)
                    }
                }
            }
        }
        return currentTabs + otherTabs + sessions + hosts
    }

    private var actionResults: [Result] {
        var results: [Result] = []
        let online = model.hosts.filter { $0.host.monitored && $0.connectionState == .online && !$0.creatingSession }
        for host in online {
            results.append(
                Result(
                    id: "new-session/\(host.id)", title: String(localized: "New Session"),
                    subtitle: model.hosts.count > 1 ? String(localized: "On \(host.host.name)") : nil,
                    icon: .symbol("plus.rectangle.on.rectangle"), action: .newSession(host),
                    names: [String(localized: "New Session"), host.host.name]))
        }
        if let open = openWindow {
            let tabName = open.window.displayName ?? String(localized: "Tab")
            if open.host.creatingIn == nil {
                results.append(
                    Result(
                        id: "new-tab", title: String(localized: "New Tab"), subtitle: open.sessionName,
                        icon: .symbol("plus"), shortcut: "⌘T", action: .newTab, names: [String(localized: "New Tab")]))
            }
            results.append(
                Result(
                    id: "rename-tab", title: String(localized: "Rename Tab"), subtitle: tabName, icon: .symbol("pencil"),
                    action: .renameTab, names: [String(localized: "Rename Tab")]))
            if !open.window.panes.isEmpty {
                results.append(
                    Result(
                        id: "files", title: String(localized: "Files"),
                        subtitle: tabName, icon: .symbol("folder"), action: .files,
                        names: [String(localized: "Files"), String(localized: "Browse Files")]))
            }
            if model.isUnread(open.window, on: open.host) {
                results.append(
                    Result(
                        id: "mark-read", title: String(localized: "Mark as Read"), subtitle: tabName,
                        icon: .symbol("envelope.open"), action: .markRead, names: [String(localized: "Mark as Read")]))
            } else {
                results.append(
                    Result(
                        id: "mark-unread", title: String(localized: "Mark as Unread"), subtitle: tabName,
                        icon: .symbol("envelope.badge"), action: .markUnread,
                        names: [String(localized: "Mark as Unread")]))
            }
        }
        results += [
            Result(
                id: "activity", title: String(localized: "Activity"), subtitle: nil, icon: .symbol("eye"),
                action: .activity, names: [String(localized: "Activity")]),
            Result(
                id: "network", title: String(localized: "Network Diagnostics"), subtitle: nil,
                icon: .symbol("stethoscope"), action: .networkDiagnostics,
                names: [String(localized: "Network Diagnostics")]),
            Result(
                id: "settings", title: String(localized: "Settings"), subtitle: nil, icon: .symbol("gearshape"),
                action: .settings, names: [String(localized: "Settings")]),
            Result(
                id: "add-host", title: String(localized: "Add Host"), subtitle: nil, icon: .symbol("plus.circle"),
                action: .addHost, names: [String(localized: "Add Host")]),
        ]
        return results
    }

    /// The open tab, when the page shows one that the lists have.
    private var openWindow: (host: HostModel, window: WindowSummary, sessionName: String)? {
        guard let selection = model.selection, let host = model.host(selection.hostID), host.host.monitored,
            let window = host.window(selection.windowID, in: selection.sessionID)
        else { return nil }
        let label = host.sessions.first { $0.id == selection.sessionID }?.label ?? ""
        return (host, window, label.isEmpty ? String(localized: "Session") : label)
    }

    // MARK: matching

    /// Lowercased, without diacritics or spaces (so "rex mob" finds "Rex mobile").
    static func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .filter { !$0.isWhitespace }
    }

    /// The results that match `needle`, best first (ties keep their order). The title counts in
    /// full; the other names (titles, paths, programs) at `secondaryWeight`.
    static func ranked(_ results: [Result], by needle: String) -> [Result] {
        let scored = results.enumerated().compactMap { index, result -> (Int, Result)? in
            var best: Double = 0
            for (position, name) in result.names.enumerated() {
                guard let score = score(needle, in: name) else { continue }
                best = max(best, position == 0 ? score : score * secondaryWeight)
            }
            guard best > 0 else { return nil }
            var result = result
            result.score = best
            return (index, result)
        }
        return scored.sorted { a, b in a.1.score != b.1.score ? a.1.score > b.1.score : a.0 < b.0 }.map(\.1)
    }

    static let secondaryWeight = 0.6

    /// A simple subsequence score: nil unless every character of `needle` (already `normalized`)
    /// appears in `text` in order. Each match scores 1, more right after the previous match
    /// (`consecutiveBonus`) or at the start of a word (`wordStartBonus`); every skipped character
    /// before the first match costs a little. The best of the starts at each place the first
    /// character occurs.
    static func score(_ needle: String, in text: String) -> Double? {
        let query = Array(needle)
        guard !query.isEmpty else { return nil }
        let haystack = Array(text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil))
        let original = Array(text)
        guard haystack.count == original.count else { return fallbackScore(query, in: haystack) }
        var best: Double?
        for start in haystack.indices where haystack[start] == query[0] {
            var total = 1 + (isWordStart(original, start) ? wordStartBonus : 0) - Double(start) * 0.05
            var last = start
            var position = start + 1
            var matched = 1
            while matched < query.count, position < haystack.count {
                if haystack[position] == query[matched] {
                    total += 1
                    if position == last + 1 { total += consecutiveBonus }
                    if isWordStart(original, position) { total += wordStartBonus }
                    last = position
                    matched += 1
                }
                position += 1
            }
            guard matched == query.count else { break }  // later starts match even less
            best = max(best ?? total, total)
        }
        return best.map { max($0, 0.1) }
    }

    static let consecutiveBonus = 2.0
    static let wordStartBonus = 3.0

    /// Folding changed the length (a ligature): plain subsequence, no bonuses.
    private static func fallbackScore(_ query: [Character], in haystack: [Character]) -> Double? {
        var matched = 0
        for character in haystack where matched < query.count && character == query[matched] { matched += 1 }
        return matched == query.count ? Double(matched) : nil
    }

    /// The first character, or one after a separator or a lower-to-upper case change.
    private static func isWordStart(_ text: [Character], _ index: Int) -> Bool {
        guard index > 0 else { return true }
        let previous = text[index - 1]
        if !(previous.isLetter || previous.isNumber) { return true }
        return previous.isLowercase && text[index].isUppercase
    }
}

/// A result: a program tile for a tab (a symbol otherwise), the title and the subtitle, and the
/// keyboard shortcut or the unread dot on the trailing side.
private struct PaletteRow: View {
    let result: CommandPalette.Result
    /// What the row sits on (the tile's badge ring is cut out of it).
    let background: Color

    var body: some View {
        HStack(spacing: Tokens.Space.m) {
            icon
            VStack(alignment: .leading, spacing: 0) {
                Text(result.title)
                    .font(Tokens.Font.body)
                    .foregroundStyle(Tokens.Palette.ink)
                    .lineLimit(1)
                if let subtitle = result.subtitle {
                    Text(subtitle)
                        .font(Tokens.Font.detail)
                        .foregroundStyle(Tokens.Palette.muted)
                        .lineLimit(1)
                }
            }
            .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
            Spacer(minLength: Tokens.Space.s)
            if result.unread {
                Circle()
                    .fill(Tokens.Palette.accent)
                    .frame(width: Tokens.Size.dot, height: Tokens.Size.dot)
                    .accessibilityLabel(Text("Unread"))
            }
            if let shortcut = result.shortcut {
                Text(verbatim: shortcut)
                    .font(Tokens.Font.mono)
                    .foregroundStyle(Tokens.Palette.muted)
                    .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }

    @ViewBuilder private var icon: some View {
        switch result.icon {
        case .program(let program, let status):
            ProgramTile(
                kind: program?.kind ?? .shell, name: program?.name ?? "", status: status, size: Tokens.Size.tile,
                ring: background, speaksStatus: false)
        case .symbol(let name):
            Image(systemName: name)
                .font(Tokens.Font.body)
                .foregroundStyle(Tokens.Palette.accent)
                .frame(width: Tokens.Size.tile, height: Tokens.Size.tile)
                .accessibilityHidden(true)
        }
    }
}
