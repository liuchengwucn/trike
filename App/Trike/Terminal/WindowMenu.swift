import SwiftUI

/// What the ⋯ menu asks the terminal page to do (after the sheet has gone, so a confirmation or a
/// rename alert can show).
enum WindowMenuAction: Hashable {
    case splitRight, splitDown, toggleZoom, closePane
    case newTab, renameTab, toggleUnread, moveLeft, moveRight, closeTab
    case renameSession, endSession
    case files, changes, settings, commandPalette
}

/// The terminal page's ⋯ menu: a sheet of grouped cards, each row an icon and a title,
/// no captions. The pane (split, local zoom, close), the tab (new, rename, mark unread, move,
/// close), the session (rename, end) and the rest (the focused pane's files and its folder's git
/// changes, settings; the command palette with a hardware keyboard). Paste and attach are not here: the dock has them (with a
/// hardware keyboard too), the key bar and the compose box while they show (what is
/// already on screen is not repeated). A sheet rather than a `Menu`, which cannot group rows into
/// cards.
struct WindowMenu: View {
    /// What applies now.
    struct Context {
        /// The window has more than one pane, or one is zoomed: zoom (or restore) applies.
        var canZoom = false
        var zoomed = false
        var canSplit = false
        /// More than one pane: Close Pane (a single pane closes with its tab).
        var canClosePane = false
        var canCreateTab = false
        var canMoveLeft = false
        var canMoveRight = false
        /// The window is listed: rename, mark unread and close apply.
        var hasTab = false
        /// The window reads as unread (it was marked so): the row marks it read instead.
        var unread = false
        var hasSession = false
        /// A hardware keyboard is attached: the command palette (⌘K) is listed.
        var hardwareKeyboard = false
        /// A pane has the page's focus: its machine's files can be browsed.
        var canAttach = false
    }

    let context: Context
    /// One column (iPhone): a sheet tall enough for every group at the default text size
    /// (`compactDetent`), that drags to full height. Otherwise a form sheet (a bottom sheet would
    /// cover the pane bar and cut the rows off).
    let compact: Bool
    let choose: (WindowMenuAction) -> Void

    /// The iPhone's first height for a one-pane window: its four groups just fit on a 6.3-inch
    /// phone at the default text size (a smaller phone or larger text: the sheet scrolls or drags
    /// up). A split window adds Zoom and Close Pane rows: its menu opens at full height.
    private static let compactDetent = PresentationDetent.fraction(0.8)

    private struct Row: Identifiable {
        let action: WindowMenuAction
        let title: LocalizedStringKey
        let systemImage: String
        var destructive = false
        var enabled = true
        var id: WindowMenuAction { action }
    }

    private var groups: [[Row]] {
        var pane = [
            Row(action: .splitRight, title: "Split Right", systemImage: "rectangle.split.2x1", enabled: context.canSplit),
            Row(action: .splitDown, title: "Split Down", systemImage: "rectangle.split.1x2", enabled: context.canSplit),
        ]
        if context.canZoom {
            pane.append(
                context.zoomed
                    ? Row(action: .toggleZoom, title: "Restore Layout", systemImage: "arrow.down.right.and.arrow.up.left")
                    : Row(action: .toggleZoom, title: "Zoom Pane", systemImage: "arrow.up.left.and.arrow.down.right"))
        }
        if context.canClosePane {
            pane.append(Row(action: .closePane, title: "Close Pane", systemImage: "xmark.square", destructive: true))
        }
        let tab = [
            Row(action: .newTab, title: "New Tab", systemImage: "plus", enabled: context.canCreateTab),
            Row(action: .renameTab, title: "Rename Tab", systemImage: "pencil", enabled: context.hasTab),
            context.unread
                ? Row(action: .toggleUnread, title: "Mark as Read", systemImage: "envelope.open", enabled: context.hasTab)
                : Row(action: .toggleUnread, title: "Mark as Unread", systemImage: "envelope.badge", enabled: context.hasTab),
            Row(action: .moveLeft, title: "Move Left", systemImage: "arrow.left", enabled: context.canMoveLeft),
            Row(action: .moveRight, title: "Move Right", systemImage: "arrow.right", enabled: context.canMoveRight),
            Row(action: .closeTab, title: "Close Tab", systemImage: "xmark", destructive: true, enabled: context.hasTab),
        ]
        let session = [
            Row(action: .renameSession, title: "Rename Session", systemImage: "pencil", enabled: context.hasSession),
            Row(
                action: .endSession, title: "End Session", systemImage: "stop.circle", destructive: true,
                enabled: context.hasSession),
        ]
        var other = [
            Row(action: .files, title: "Files", systemImage: "folder", enabled: context.canAttach),
            Row(action: .changes, title: "View Changes", systemImage: "arrow.triangle.branch", enabled: context.canAttach),
            Row(action: .settings, title: "Settings", systemImage: "gearshape"),
        ]
        if context.hardwareKeyboard {
            other.append(Row(action: .commandPalette, title: "Command Palette", systemImage: "magnifyingglass"))
        }
        return [pane, tab, session, other]
    }

    /// The menu's full height, so the iPad's form sheet can fit it instead of scrolling a little.
    @State private var contentHeight: CGFloat?

    var body: some View {
        ScrollView {
            VStack(spacing: Tokens.Space.l) {
                ForEach(Array(groups.enumerated()), id: \.offset) { _, rows in
                    card(rows)
                }
            }
            .padding(.horizontal, Tokens.Space.l)
            .padding(.top, Tokens.Space.xl)
            .padding(.bottom, Tokens.Space.l)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .modifier(FittedFormSheet(enabled: !compact, height: contentHeight))
        .background(Tokens.Palette.page)
        .presentationDetents(
            compact && !context.canClosePane && !context.canZoom ? [Self.compactDetent, .large] : [.large])
        .presentationDragIndicator(.visible)
        .presentationBackground(Tokens.Palette.page)
    }

    private func card(_ rows: [Row]) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                if index > 0 {
                    // From the titles' keyline, as in a grouped list.
                    Rectangle()
                        .fill(Tokens.Palette.line)
                        .frame(height: Tokens.Size.hairline)
                        .padding(.leading, Tokens.Space.l + Tokens.Size.smallTile + Tokens.Space.m)
                }
                Button {
                    choose(row.action)
                } label: {
                    MenuRowLabel(title: row.title, systemImage: row.systemImage, destructive: row.destructive)
                }
                .buttonStyle(MenuRowStyle())
                .disabled(!row.enabled)
            }
        }
        .background(Tokens.Palette.surface)
        .clipShape(RoundedRectangle(cornerRadius: Tokens.Radius.card, style: .continuous))
    }
}

private struct MenuRowLabel: View {
    let title: LocalizedStringKey
    let systemImage: String
    let destructive: Bool
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        HStack(spacing: Tokens.Space.m) {
            Image(systemName: systemImage)
                .font(Tokens.Font.body)
                .frame(width: Tokens.Size.smallTile)
                .accessibilityHidden(true)
            Text(title)
                .font(Tokens.Font.body)
            Spacer(minLength: 0)
        }
        .foregroundStyle(!isEnabled ? Tokens.Palette.muted : destructive ? Tokens.Palette.danger : Tokens.Palette.ink)
        .padding(.horizontal, Tokens.Space.l)
        .frame(minHeight: Tokens.Size.touch)
        .contentShape(Rectangle())
    }
}

/// A row on the `key` plate while pressed, as a list row highlights.
private struct MenuRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed ? Tokens.Palette.key : Color.clear)
    }
}

/// On iPad: a form sheet as tall as the menu (`idealHeight`), so it doesn't open a few points short
/// and scroll; the system still caps it at the screen. On iPhone nothing changes (detents).
private struct FittedFormSheet: ViewModifier {
    let enabled: Bool
    let height: CGFloat?

    func body(content: Content) -> some View {
        if enabled {
            content
                .frame(idealHeight: height)
                .presentationSizing(.form.fitted(horizontal: false, vertical: true))
        } else {
            content
        }
    }
}
