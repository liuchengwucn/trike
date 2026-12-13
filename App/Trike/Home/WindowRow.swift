import SwiftUI
import TrikeSession

/// A window's row (a tab on the desktop): the program tile of its Rex-focused pane, badged while a
/// pane works or waits; its name; a second line with the pane count and what the most urgent pane
/// is doing ("2 panes · Waiting for permission"), else the working directory; and an unread dot.
/// The list's navigation link adds the chevron.
struct WindowRow: View {
    let window: WindowSummary
    /// News the user has not seen yet, or marked unread (`AppModel.isUnread`).
    var unread = false
    /// The host is disconnected: the row is greyed (its statuses are gone already).
    var dimmed = false
    /// What the row sits on (the badge's ring is cut out of it).
    var background: Color = Tokens.Palette.surface
    /// At the accessibility sizes the lines wrap rather than cut the name or the path short.
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let pane = window.focusedPane
        HStack(spacing: Tokens.Space.m) {
            ProgramTile(
                kind: pane?.program?.kind ?? .shell, name: pane?.program?.name ?? "", status: window.status,
                size: Tokens.Size.tile, ring: background, speaksStatus: false)
            VStack(alignment: .leading, spacing: 0) {
                Text(window.displayName ?? String(localized: "Tab"))
                    .font(Tokens.Font.body)
                    .foregroundStyle(dimmed ? Tokens.Palette.muted : Tokens.Palette.ink)
                    .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                if let detail {
                    detail.text
                        .lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
                        // A path keeps its last folder in sight.
                        .truncationMode(detail.isPath ? .middle : .tail)
                }
            }
            // Hairlines start on the title's keyline, not under the tile.
            .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
            Spacer(minLength: 0)
            if unread {
                Circle()
                    .fill(Tokens.Palette.accent)
                    .frame(width: Tokens.Size.dot, height: Tokens.Size.dot)
                    .accessibilityLabel(Text("Unread"))
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// "2 panes · Waiting for permission · Allow Bash?" (the waiting part in amber, an error in
    /// red); without either, the focused pane's working directory.
    private var detail: (text: Text, isPath: Bool)? {
        var parts: [Text] = []
        if window.panes.count > 1 {
            parts.append(Text("\(window.panes.count) panes"))
        }
        if let status = window.status, let text = Self.statusText(status) {
            let color: Color =
                switch status.state {
                case .blocked: Tokens.Palette.amber
                case .error: Tokens.Palette.danger
                default: Tokens.Palette.muted
                }
            parts.append(Text(text).foregroundStyle(dimmed ? Tokens.Palette.muted : color))
        }
        if parts.isEmpty {
            guard let path = Self.shortPath(window.focusedPane?.pwd) else { return nil }
            return (Text(verbatim: path).font(Tokens.Font.mono).foregroundStyle(Tokens.Palette.muted), true)
        }
        let line = parts.dropFirst().reduce(parts[0]) { $0 + Text(verbatim: " · ") + $1 }
        return (line.font(Tokens.Font.detail).foregroundStyle(Tokens.Palette.muted), false)
    }

    /// What the pane is doing: "Waiting for permission · Allow Bash?", the program's own words
    /// while it works or after it failed or finished ("Working" / "Error" / "Done" without them).
    static func statusText(_ status: BlockStatus) -> String? {
        let text = status.text?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        switch status.state {
        case .blocked:
            guard let waiting = status.waitingLabel else { return nil }
            return text.map { "\(waiting) · \($0)" } ?? waiting
        case .working:
            if let text { return text }
            if let progress = status.progress, progress > 0 {
                let percent = (Double(progress) / 100).formatted(.percent)
                return String(localized: "Working · \(percent)")
            }
            return status.stateLabel
        case .error, .done:
            return text ?? status.stateLabel
        case .idle:
            return nil
        }
    }

    /// The path with the home folder as `~` (`/Users/rex/code` → `~/code`).
    static func shortPath(_ path: String?) -> String? {
        guard let path = path?.nilIfEmpty else { return nil }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        // "", "Users"|"home", name, …
        guard parts.count >= 3, parts[0].isEmpty, parts[1] == "Users" || parts[1] == "home", !parts[2].isEmpty
        else { return path }
        let rest = parts.dropFirst(3).joined(separator: "/")
        return rest.isEmpty ? "~" : "~/\(rest)"
    }
}

extension String {
    /// Nil for an empty string.
    fileprivate var nilIfEmpty: String? { isEmpty ? nil : self }
}
