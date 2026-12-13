import SwiftUI
import TrikeSession

/// The activity view: every connected host's windows that a program is busy in or has
/// news from, in three groups: Needs You (a pane waits for the user or failed), Working, and Done
/// (finished within `doneWindow`). Each row is a window: its program tile, name, "session · host",
/// what it is doing, and how long ago its status changed; newest first. A tap opens the window.
struct ActivityView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    /// How long a finished window stays under Done.
    nonisolated static let doneWindow: TimeInterval = 24 * 60 * 60

    /// One row: a window on a host, with its most urgent status.
    struct Item: Identifiable {
        let host: HostModel
        let window: WindowSummary
        let status: BlockStatus
        let sessionName: String
        var id: String { AppModel.windowKey(hostID: host.id, sessionID: window.sessionID, windowID: window.id) }
    }

    enum Group: CaseIterable {
        case needsYou, working, done

        var title: LocalizedStringKey {
            switch self {
            case .needsYou: "Needs You"
            case .working: "Working"
            case .done: "Done"
            }
        }

        init?(_ status: BlockStatus, now: Date) {
            switch status.state {
            case .blocked, .error: self = .needsYou
            case .working: self = .working
            case .done:
                guard let date = status.updatedAt, now.timeIntervalSince(date) < ActivityView.doneWindow else { return nil }
                self = .done
            case .idle: return nil
            }
        }
    }

    var body: some View {
        NavigationStack {
            // The relative times and the 24 h cut follow the clock.
            TimelineView(.periodic(from: .now, by: 30)) { context in
                content(now: context.date)
            }
            .navigationTitle("Activity")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDragIndicator(.visible)
        .presentationBackground(Tokens.Palette.page)
    }

    @ViewBuilder private func content(now: Date) -> some View {
        let groups = Self.groups(model.hosts, now: now)
        if groups.isEmpty {
            ContentUnavailableView("Nothing running", systemImage: "eye")
                .foregroundStyle(Tokens.Palette.muted)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Tokens.Palette.page)
        } else {
            List {
                ForEach(groups, id: \.group) { entry in
                    Section {
                        ForEach(entry.items) { item in
                            Button {
                                open(item)
                            } label: {
                                ActivityRow(item: item, now: now, unread: model.isUnread(item.window, on: item.host))
                            }
                            .buttonStyle(.plain)
                            .listRowBackground(Tokens.Palette.surface)
                        }
                    } header: {
                        Text(entry.group.title)
                            .font(Tokens.Font.group)
                            .foregroundStyle(Tokens.Palette.muted)
                            .textCase(nil)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(Tokens.Palette.page)
            .environment(\.defaultMinListRowHeight, Tokens.Size.row)
        }
    }

    /// The non-empty groups, in order, each newest first (a status without a time last).
    static func groups(_ hosts: [HostModel], now: Date) -> [(group: Group, items: [Item])] {
        var byGroup: [Group: [Item]] = [:]
        for host in hosts where host.host.monitored {
            for session in host.sessions {
                let name = session.label.isEmpty ? String(localized: "Session") : session.label
                for window in host.windows(in: session.id) {
                    guard let status = window.status, let group = Group(status, now: now) else { continue }
                    byGroup[group, default: []].append(
                        Item(host: host, window: window, status: status, sessionName: name))
                }
            }
        }
        return Group.allCases.compactMap { group in
            guard let items = byGroup[group], !items.isEmpty else { return nil }
            // Ties in a fixed order, so rows never swap places on a redraw.
            let sorted = items.sorted { a, b in
                let (x, y) = (a.status.updatedAt ?? .distantPast, b.status.updatedAt ?? .distantPast)
                return x != y ? x > y : a.id < b.id
            }
            return (group, sorted)
        }
    }

    private func open(_ item: Item) {
        dismiss()
        model.reveal(item.window, on: item.host)
    }
}

/// A window in the activity view: the program tile (badged), the window's name and the relative
/// time, "session · host" (with `WorkingDots` under the time while it works), and what it is doing
/// in its status color.
private struct ActivityRow: View {
    let item: ActivityView.Item
    let now: Date
    let unread: Bool

    var body: some View {
        let pane = item.window.focusedPane
        HStack(spacing: Tokens.Space.m) {
            ProgramTile(
                kind: pane?.program?.kind ?? .shell, name: pane?.program?.name ?? "", status: item.status,
                size: Tokens.Size.tile, speaksStatus: false)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: Tokens.Space.s) {
                    Text(item.window.displayName ?? String(localized: "Tab"))
                        .font(Tokens.Font.body)
                        .foregroundStyle(Tokens.Palette.ink)
                        .lineLimit(1)
                    Spacer(minLength: Tokens.Space.xs)
                    if unread {
                        // Beside the time, which keeps its column.
                        Circle()
                            .fill(Tokens.Palette.accent)
                            .frame(width: Tokens.Size.dot, height: Tokens.Size.dot)
                            .accessibilityLabel(Text("Unread"))
                    }
                    if let date = item.status.updatedAt {
                        // Rex's clock may run a little ahead of the phone's: never "in 5 sec".
                        Text(min(date, now), format: .relative(presentation: .named, unitsStyle: .abbreviated))
                            .font(Tokens.Font.detail)
                            .foregroundStyle(Tokens.Palette.muted)
                            .lineLimit(1)
                            .layoutPriority(1)
                    }
                }
                HStack(spacing: Tokens.Space.s) {
                    Text(verbatim: "\(item.sessionName) · \(item.host.host.name)")
                        .font(Tokens.Font.detail)
                        .foregroundStyle(Tokens.Palette.muted)
                        .lineLimit(1)
                    if item.status.state == .working {
                        // Under the time, on the trailing edge.
                        Spacer(minLength: Tokens.Space.xs)
                        WorkingDots()
                    }
                }
                if let text = statusText {
                    Text(text)
                        .font(Tokens.Font.detail)
                        .foregroundStyle(statusColor)
                        .lineLimit(2)
                }
            }
            .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
        }
        .padding(.vertical, Tokens.Space.xs)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }

    /// What the window's most urgent pane is doing, unless it only repeats its group's title
    /// ("Working", "Done").
    private var statusText: String? {
        guard let text = WindowRow.statusText(item.status) else { return nil }
        if item.status.state == .working || item.status.state == .done, text == item.status.stateLabel { return nil }
        return text
    }

    private var statusColor: Color {
        switch item.status.state {
        case .blocked: Tokens.Palette.amber
        case .error: Tokens.Palette.danger
        default: Tokens.Palette.muted
        }
    }
}
