import SwiftUI
import TrikeSession

/// A session's quiet group label above its card of windows: its name, its `StatusMark` (a hollow
/// accent ring while a pane works, a solid amber dot while one waits for the user, red after an
/// error), its window count, then "+" (a new window with a shell; a spinner while it is made) and
/// the fold chevron. A smaller solid accent dot after the window count says one of its windows is
/// unread. Tapping the label folds the section too.
struct SessionHeader: View {
    let session: SessionSummary
    let windowCount: Int
    let collapsed: Bool
    /// Any of its windows is unread.
    var unread = false
    let creating: Bool
    let canCreate: Bool
    let toggle: () -> Void
    let create: () -> Void
    /// Rename Session / End Session (the ⋯ menu and a long press); nil hides them (a disconnected host).
    var rename: (() -> Void)?
    var end: (() -> Void)?

    var body: some View {
        HStack(spacing: 0) {
            Button(action: toggle) {
                HStack(spacing: Tokens.Space.s) {
                    Text(name)
                        .font(Tokens.Font.group)
                        .foregroundStyle(Tokens.Palette.muted)
                        .lineLimit(1)
                    StatusMark(session.counts)
                    Text("\(windowCount) tabs")
                        .font(Tokens.Font.detail)
                        .foregroundStyle(Tokens.Palette.muted)
                        .lineLimit(1)
                        .layoutPriority(-1)
                    if unread {
                        // Tied to the count (which windows), apart from the status dot by the name.
                        Circle()
                            .fill(Tokens.Palette.accent)
                            .frame(width: Tokens.Size.smallDot, height: Tokens.Size.smallDot)
                            .padding(.leading, -Tokens.Space.xs)
                    }
                    Spacer(minLength: 0)
                }
                .frame(minHeight: Tokens.Size.touch)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(accessibilityText))
            .accessibilityValue(collapsed ? Text("Collapsed") : Text("Expanded"))
            .accessibilityAddTraits(.isButton)
            .contextMenu { menuItems }
            menuButton
            createButton
            Button(action: toggle) {
                Image(systemName: "chevron.right")
                    .font(Tokens.Font.detail.weight(.semibold))
                    .foregroundStyle(Tokens.Palette.muted)
                    .rotationEffect(.degrees(collapsed ? 0 : 90))
                    // The glyph on the trailing edge, over the rows' chevrons.
                    .frame(width: Tokens.Size.touch, height: Tokens.Size.touch, alignment: .trailing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHidden(true)  // the label's button folds too, and speaks the state
        }
        .textCase(nil)
    }

    private var name: String {
        session.label.isEmpty ? String(localized: "Session") : session.label
    }

    /// "work, 3 tabs, Working"
    private var accessibilityText: String {
        var parts = [name, String(localized: "\(windowCount) tabs")]
        if unread { parts.append(String(localized: "Unread")) }
        if session.counts.blocked > 0 {
            parts.append(String(localized: "Waiting"))
        } else if session.counts.error > 0 {
            parts.append(String(localized: "Error"))
        } else if session.counts.working > 0 {
            parts.append(String(localized: "Working"))
        }
        return parts.joined(separator: ", ")
    }

    @ViewBuilder private var menuItems: some View {
        if let rename {
            Button(action: rename) { Label("Rename Session", systemImage: "pencil") }
        }
        if let end {
            Divider()
            Button(role: .destructive, action: end) { Label("End Session", systemImage: "stop.circle") }
        }
    }

    @ViewBuilder private var menuButton: some View {
        if rename != nil || end != nil {
            Menu {
                menuItems
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(Tokens.Font.body)
                    .foregroundStyle(Tokens.Palette.muted)
                    .frame(width: Tokens.Size.touch, height: Tokens.Size.touch)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Session Actions"))
        }
    }

    @ViewBuilder private var createButton: some View {
        if creating {
            ProgressView()
                .controlSize(.small)
                .frame(width: Tokens.Size.touch, height: Tokens.Size.touch)
        } else {
            Button(action: create) {
                Image(systemName: "plus.circle")
                    .font(Tokens.Font.body)
                    .foregroundStyle(canCreate ? Tokens.Palette.muted : Tokens.Palette.line)
                    .frame(width: Tokens.Size.touch, height: Tokens.Size.touch)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canCreate)
            .accessibilityLabel(Text("New Tab"))
        }
    }
}
