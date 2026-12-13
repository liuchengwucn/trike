import Observation
import SwiftUI
import TrikeSession

/// The page's bridges, one per shown pane. `make` is the window session's renderer factory: a pane
/// shown again gets a new bridge (a bridge's streams serve one `BlockSession`), which replaces the
/// old one here; the old one lives on with the session that is giving its block back.
@MainActor
@Observable
final class PaneBridges {
    private(set) var byPane: [String: GhosttyBridge] = [:]
    /// Sets up each new bridge (its callbacks into the page) before its session is made.
    @ObservationIgnored var configure: ((String, GhosttyBridge) -> Void)?

    subscript(blockID: String) -> GhosttyBridge? { byPane[blockID] }

    func make(_ blockID: String) -> GhosttyBridge {
        let bridge = GhosttyBridge()
        configure?(blockID, bridge)
        byPane[blockID] = bridge
        return bridge
    }

    /// Drops the bridges of panes no longer shown.
    func prune(keeping shown: Set<String>) {
        let kept = byPane.filter { shown.contains($0.key) }
        if kept.count != byPane.count { byPane = kept }
    }
}

/// The libghostty view, sized by SwiftUI (it refits its grid in `layoutSubviews`).
struct TerminalSurface: UIViewRepresentable {
    let bridge: GhosttyBridge

    func makeUIView(context: Context) -> TrikeTerminalView { bridge.view }
    func updateUIView(_ view: TrikeTerminalView, context: Context) {}
}

/// One pane: its terminal, the first-load overlay until the first screen is drawn, and the frozen
/// screen while it reloads. The page makes a new `PaneView` for every new `BlockSession` (`.id`).
struct PaneView: View {
    let bridge: GhosttyBridge
    let session: BlockSession
    @Environment(\.scenePhase) private var scenePhase
    /// The screen as it was before a reload (reseed) started; shown until the new screen is drawn.
    @State private var freeze: Freeze?
    /// The first seed has been drawn (the first-load overlay faded out). Reloads freeze only after.
    @State private var firstDrawn = false
    /// The screen taken when the app started to leave the foreground (`.inactive`, or straight to
    /// `.background`) while live: by `.parked` the scene is in the background, and a snapshot of
    /// the Metal view then may come back blank. Dropped when the app is active again.
    @State private var parkImage: UIImage?

    /// A reload under way. `image` is nil when the snapshot failed (no window, zero size): only
    /// the scrim shows then.
    private struct Freeze {
        let image: UIImage?
        /// Started by `park()`: coming back within the grace period reseeds without reconnecting,
        /// so no "Reconnecting" text. Cleared once a real reconnect starts (`.connecting`,
        /// `.disconnected`, `.suspended`).
        var quiet: Bool
    }

    var body: some View {
        TerminalSurface(bridge: bridge)
            .overlay { loadingOverlay }
            .onChange(of: session.state, initial: true) { _, state in updateFreeze(for: state) }
            .onChange(of: scenePhase) { _, phase in
                switch phase {
                case .active:
                    parkImage = nil
                default:
                    guard parkImage == nil, firstDrawn, session.state == .live else { return }
                    parkImage = bridge.snapshot()
                }
            }
    }

    // MARK: overlays

    /// First load: the terminal background, a spinner and the step, until the first seed is drawn.
    /// Reload: the old screen (frozen), a scrim and a small capsule, until the new screen is drawn.
    @ViewBuilder private var loadingOverlay: some View {
        if !firstDrawn, let text = Self.firstLoadText(session.state, seeded: session.hasSeeded) {
            PaneLoading(text: text, background: Color(uiColor: bridge.background))
                .transition(.opacity)
        } else if let freeze {
            ZStack {
                if let image = freeze.image {
                    // At its own size, from the top: the grid does not stretch when the area changed
                    // (keyboard shown or hidden meanwhile).
                    Image(uiImage: image)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .background(Color(uiColor: bridge.background))
                        .clipped()
                }
                Tokens.Palette.scrim
                if !freeze.quiet, let text = Self.freezeText(session.state) {
                    HStack(spacing: Tokens.Space.s) {
                        ProgressView().controlSize(.small)
                        Text(text)
                            .font(Tokens.Font.detail)
                            .foregroundStyle(Tokens.Palette.ink)
                    }
                    .padding(.horizontal, Tokens.Space.m)
                    .frame(minHeight: Tokens.Size.touch)
                    .floatingSurface(Capsule())
                }
            }
            .allowsHitTesting(false)
            .transition(.opacity)
        }
    }

    /// Seeded but not drawn yet: "Loading", except where a banner or the closed alert must show
    /// unobstructed (waiting for the retry button, given back, closed). Before the first seed, a
    /// retrying disconnect keeps "Connecting".
    private static func firstLoadText(_ state: BlockSessionState, seeded: Bool) -> String? {
        if seeded {
            switch state {
            case .disconnected(_, retrying: false), .suspended, .blockClosed: return nil
            default: return String(localized: "Loading")
            }
        }
        return switch state {
        // Retrying: still connecting as far as the user can tell (the banner, once it shows, sits
        // above the overlay), rather than a blank terminal.
        case .idle, .connecting, .parked, .disconnected(_, retrying: true): String(localized: "Connecting")
        case .sizing: String(localized: "Syncing size")
        case .seeding: String(localized: "Loading")
        default: nil
        }
    }

    /// No text in the background (parked, suspended: nobody sees it) or when it waits for the
    /// retry button (the banner says why).
    private static func freezeText(_ state: BlockSessionState) -> String? {
        switch state {
        case .parked, .suspended, .disconnected(_, retrying: false), .blockClosed: nil
        default: String(localized: "Reconnecting")
        }
    }

    /// A reload starts (a reseed after the first screen was drawn): freeze the screen as it is now,
    /// before the new seed replaces it. For `.parked`, the frame taken when the app started to
    /// leave the foreground (`parkImage`), else one taken now. A RESUME (`.disconnected` →
    /// `.live`) never reseeds, so no freeze. `.disconnected` and `.suspended` keep the freeze: the
    /// screen is not touched meanwhile, so a following `.connecting` reuses it. Back to `.live`:
    /// the first-load overlay or the freeze fades out once the seed is drawn.
    private func updateFreeze(for state: BlockSessionState) {
        switch state {
        case .connecting, .sizing, .seeding, .parked:
            if state == .connecting { freeze?.quiet = false }
            guard freeze == nil, firstDrawn else { return }
            if state == .parked {
                freeze = Freeze(image: parkImage ?? bridge.snapshot(), quiet: true)
            } else {
                freeze = Freeze(image: bridge.snapshot(), quiet: false)
            }
        case .live:
            guard freeze != nil || !firstDrawn else { return }
            let bridge = bridge
            let session = session
            Task {
                // `receiveReplay` is parsed later on Ghostty's queue: reveal only once it is drawn.
                await bridge.waitForDrawn()
                // Left `.live` again meanwhile: the overlay stays for that reload.
                guard session.state == .live else { return }
                withAnimation(.easeOut(duration: 0.2)) {
                    firstDrawn = true
                    freeze = nil
                }
            }
        case .blockClosed:
            freeze = nil
        case .disconnected, .suspended:
            freeze?.quiet = false
        case .idle:
            break
        }
    }
}

/// The terminal background with a spinner and what is under way ("Connecting").
struct PaneLoading: View {
    let text: String
    let background: Color

    var body: some View {
        ZStack {
            background
            VStack(spacing: Tokens.Space.s) {
                ProgressView()
                Text(text)
                    .font(Tokens.Font.detail)
                    .foregroundStyle(Tokens.Palette.muted)
            }
        }
        .allowsHitTesting(false)
    }
}

/// The banners of the pane that has the page's focus, under the top bar: disconnected (after a
/// short delay, so a quick retry only changes the status dot), a long RESUME, waiting for the
/// retry button, closed, the exit code, a size that did not sync. The page makes a new one when
/// the focus moves (`.id`).
struct PaneBanners: View {
    let session: BlockSession
    /// The retrying banner shows: disconnected (not resuming) for `retryBannerDelay` already.
    @State private var showRetryBanner = false
    /// A drop that a quick retry fixes only changes the status dot.
    private static let retryBannerDelay: Duration = .milliseconds(1500)
    /// A RESUME (with its retries) has run for `resumeBannerDelay`: a long outage gets a light banner.
    @State private var showResumeBanner = false
    private static let resumeBannerDelay: Duration = .seconds(5)

    var body: some View {
        VStack(spacing: Tokens.Space.s) {
            switch session.state {
            case .disconnected(let reason, retrying: true):
                if showRetryBanner && retryBannerPending {
                    BannerCapsule(
                        text: String(localized: "Disconnected, reconnecting… (\(Self.short(reason)))"),
                        systemImage: "wifi.exclamationmark", tint: Tokens.Palette.amber)
                } else if showResumeBanner && session.resuming {
                    // A RESUME taking long (still offline): no reload, no retry button.
                    BannerCapsule(
                        text: String(localized: "Network interrupted, resuming…"),
                        systemImage: "arrow.triangle.2.circlepath", tint: Tokens.Palette.amber)
                }
            case .disconnected(let reason, retrying: false):
                BannerCapsule(
                    text: String(localized: "Disconnected: \(Self.short(reason))"),
                    systemImage: "exclamationmark.triangle.fill", tint: Tokens.Palette.danger,
                    action: (String(localized: "Retry"), { session.reconnect() }))
            case .blockClosed:
                BannerCapsule(
                    text: String(localized: "Pane closed"), systemImage: "xmark.circle", tint: Tokens.Palette.muted)
            default:
                EmptyView()
            }
            if let code = session.exitCode {
                BannerCapsule(
                    text: String(localized: "Program exited (code \(code))"), systemImage: "info.circle",
                    tint: Tokens.Palette.muted)
            }
            if session.sizeSyncFailed {
                BannerCapsule(
                    text: String(localized: "Size not synced"), systemImage: "arrow.up.left.and.arrow.down.right",
                    tint: Tokens.Palette.amber)
            }
        }
        .task(id: retryBannerPending) {
            guard retryBannerPending else {
                showRetryBanner = false
                return
            }
            try? await Task.sleep(for: Self.retryBannerDelay)
            guard !Task.isCancelled else { return }
            showRetryBanner = true
        }
        .task(id: session.resuming) {
            guard session.resuming else {
                showResumeBanner = false
                return
            }
            try? await Task.sleep(for: Self.resumeBannerDelay)
            guard !Task.isCancelled else { return }
            showResumeBanner = true
        }
    }

    /// Disconnected and retrying, but not in a RESUME (which keeps the screen and only changes the
    /// status dot): the banner shows once this has held for `retryBannerDelay`. Once
    /// shown, the attempts between backoff waits keep it pending, so it does not wait again each time.
    private var retryBannerPending: Bool {
        guard !session.resuming else { return false }
        switch session.state {
        case .disconnected(_, retrying: true): return true
        case .connecting, .sizing, .seeding: return showRetryBanner
        default: return false
        }
    }

    /// A disconnect reason for a banner: the list rows' friendly headline for a connection failure,
    /// else the first line of the raw reason, cut to fit.
    private static func short(_ reason: String) -> String {
        if let headline = ConnectionFailureText.connectionHeadline(reason) { return headline }
        let line = reason.split(whereSeparator: \.isNewline).first.map(String.init) ?? reason
        return line.count > 60 ? String(line.prefix(60)) + "…" : line
    }
}
