import SwiftUI
import TrikeSession

/// The top bar's leading control.
enum TopBarLeading {
    case back, sidebar, none
}

/// The terminal page's top bar, floating on the terminal's paper: back (iPhone) or the
/// sidebar button (iPad, sidebar hidden) on the leading side; the title block (the focused pane's
/// program, the tab's name, "session ▾ · host" with the connection dot; a tap opens the tab grid,
/// as a popover anchored to it on iPad); Take Over while the Mac holds a pane, and the ⋯ button on
/// the trailing side.
struct TopBar<Grid: View>: View {
    let leading: TopBarLeading
    let onLeading: () -> Void
    let program: ProgramIdentity?
    let status: BlockStatus?
    let title: String
    let sessionName: String
    let hostName: String
    let connection: ConnectionDot.State
    /// What the tile's status dot is cut out of: the terminal's background.
    let paper: Color
    /// Set while the Mac holds a shown pane: the Take Over capsule.
    let takeOver: (() -> Void)?
    /// The tab grid shows (the title block was tapped). A popover on its title block, which iOS
    /// turns into a sheet where the width is compact.
    @Binding var showingGrid: Bool
    /// The ⋯ button was tapped (the page shows its menu sheet).
    let onMenu: () -> Void
    @ViewBuilder let grid: Grid

    var body: some View {
        HStack(spacing: Tokens.Space.m) {
            switch leading {
            case .back:
                FloatingCircleButton(systemImage: "chevron.left", label: "Back", action: onLeading)
            case .sidebar:
                FloatingCircleButton(systemImage: "sidebar.left", label: "Show Sidebar", action: onLeading)
            case .none:
                EmptyView()
            }
            titleBlock
                .frame(maxWidth: .infinity, alignment: .leading)
            if let takeOver {
                Button(action: takeOver) {
                    Text("Take Over")
                        .font(Tokens.Font.group.weight(.semibold))
                        .foregroundStyle(Tokens.Palette.accent)
                        .padding(.horizontal, Tokens.Space.l)
                        .frame(height: Tokens.Size.circle)
                        .floatingSurface(Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityHint(Text("The Mac is using this tab. Take it back to this device."))
                .transition(.opacity)
            }
            FloatingCircleButton(systemImage: "ellipsis", label: "More", action: onMenu)
        }
        .padding(.horizontal, Tokens.Space.l)
        .frame(height: Tokens.Size.topBar)
        .animation(.snappy, value: takeOver == nil)
    }

    private var titleBlock: some View {
        HStack(spacing: Tokens.Space.s) {
            ProgramTile(
                kind: program?.kind ?? .shell, name: program?.name ?? "", status: status, size: Tokens.Size.smallTile,
                ring: paper)
            VStack(alignment: .leading, spacing: 0) {
                Text(title)
                    .font(Tokens.Font.body.weight(.semibold))
                    .foregroundStyle(Tokens.Palette.ink)
                    .lineLimit(1)
                HStack(spacing: Tokens.Space.xs) {
                    ConnectionDot(state: connection)
                    Text(sessionName)
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .imageScale(.small)
                        .accessibilityHidden(true)
                    Text(verbatim: "·")
                        .accessibilityHidden(true)
                    Text(hostName)
                        .lineLimit(1)
                        .layoutPriority(-1)
                }
                .font(Tokens.Font.detail)
                .foregroundStyle(Tokens.Palette.muted)
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)  // the bar's height is fixed
        .contentShape(Rectangle())
        .onTapGesture { showingGrid = true }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(Text("Shows all tabs"))
        .popover(isPresented: $showingGrid, arrowEdge: .top) { grid }
    }
}

/// The page's connection dot: green while the focused pane is live, amber while it connects,
/// red when it is down.
struct ConnectionDot: View {
    enum State {
        case live, connecting, down

        init(_ state: BlockSessionState?) {
            switch state {
            case .live?: self = .live
            case .connecting?, .sizing?, .seeding?, .idle?, .parked?, .disconnected(_, retrying: true)?, nil:
                self = .connecting
            default: self = .down
            }
        }
    }

    let state: State

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: Tokens.Size.dot, height: Tokens.Size.dot)
            .accessibilityLabel(Text(label))
    }

    private var color: Color {
        switch state {
        case .live: Tokens.Palette.ok
        case .connecting: Tokens.Palette.amber
        case .down: Tokens.Palette.danger
        }
    }

    private var label: LocalizedStringKey {
        switch state {
        case .live: "Connected"
        case .connecting: "Connecting"
        case .down: "Disconnected"
        }
    }
}
