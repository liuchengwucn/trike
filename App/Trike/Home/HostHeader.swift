import SwiftUI

/// A host's line at the top of its part of the list: a computer, the host's name with its
/// connection dot, and "Online · 3 sessions · Direct 12 ms" (the path and latency: a disco ping
/// for a `.tailnet` host, a WebSocket ping round trip for a `.system` one). Tapping it folds the
/// host's sessions. A small spinner beside the dot while lists already shown re-sync. The ⋯ menu
/// (also a long press) has New Session, Network Diagnostics, Edit Host, and Disconnect or Reconnect.
struct HostHeader: View {
    let host: HostModel
    let collapsed: Bool
    let toggle: () -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.dynamicTypeSize) private var typeSize
    /// How often a `.system` host's round trip is measured while the header shows (as often as
    /// the `.tailnet` hosts' pings).
    private static let roundTripRefresh = TailnetService.pingInterval

    var body: some View {
        let state = host.connectionState
        HStack(spacing: 0) {
            Button(action: toggle) {
                HStack(spacing: Tokens.Space.m) {
                    Image(systemName: "desktopcomputer")
                        .font(Tokens.Font.title)
                        .foregroundStyle(Tokens.Palette.ink)
                        // Fixed like the tiles: on their column, so the name starts on the rows'
                        // title keyline.
                        .dynamicTypeSize(...DynamicTypeSize.large)
                        .frame(width: Tokens.Size.tile)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: Tokens.Space.s) {
                            Text(host.host.name)
                                .font(Tokens.Font.title)
                                .foregroundStyle(Tokens.Palette.ink)
                                .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                            Circle()
                                .fill(HostStateText.color(state))
                                .frame(width: Tokens.Size.dot, height: Tokens.Size.dot)
                                .accessibilityHidden(true)
                            if refreshing {
                                // Lists already shown are being synced again (a reconnect).
                                ProgressView()
                                    .controlSize(.mini)
                                    .accessibilityLabel(Text("Updating"))
                            }
                        }
                        Text(subtitle(state))
                            .font(Tokens.Font.detail)
                            .foregroundStyle(Tokens.Palette.muted)
                            .lineLimit(typeSize.isAccessibilitySize ? 3 : 2)
                    }
                    Spacer(minLength: 0)
                }
                .frame(minHeight: Tokens.Size.touch)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityValue(collapsed ? Text("Collapsed") : Text("Expanded"))
            .accessibilityHint(Text("Shows or hides the host's sessions"))
            Menu {
                HostMenuItems(host: host)
            } label: {
                Image(systemName: "ellipsis")
                    .font(Tokens.Font.body.weight(.semibold))
                    .foregroundStyle(Tokens.Palette.ink)
                    // The glyph on the trailing edge, over the rows' chevrons.
                    .frame(width: Tokens.Size.touch, height: Tokens.Size.touch, alignment: .trailing)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(Text("Host Actions"))
        }
        .textCase(nil)
        .contextMenu { HostMenuItems(host: host) }
        .task(id: host.host.route == .system && state == .online) {
            guard host.host.route == .system, state == .online else { return }
            while !Task.isCancelled {
                await host.measureRoundTrip()
                try? await Task.sleep(for: Self.roundTripRefresh)
            }
        }
    }

    /// The host's lists, already on screen, are being synced again.
    private var refreshing: Bool {
        host.host.monitored
            && ListLoadingState(
                phase: host.listPhase, loaded: host.listsLoaded, lastFailure: host.listFailure,
                graceOver: host.firstLoadGraceOver
            ).refreshing
    }

    /// "Online · 3 sessions · Direct 12 ms"; the sessions and the path only while online.
    private func subtitle(_ state: HostModel.ConnectionState) -> String {
        var parts = [HostStateText.text(state)]
        if state == .online {
            parts.append(String(localized: "\(host.sessions.count) sessions"))
            if let path = model.pathText(for: host) { parts.append(path) }
        }
        return parts.joined(separator: " · ")
    }
}

/// The host's menu: New Session (while connected), Network Diagnostics, Edit Host, Disconnect /
/// Reconnect.
private struct HostMenuItems: View {
    let host: HostModel
    @Environment(AppModel.self) private var model

    var body: some View {
        if host.host.monitored {
            Button {
                Task { await model.newSession(on: host) }
            } label: {
                Label("New Session", systemImage: "plus.rectangle.on.rectangle")
            }
            .disabled(host.creatingSession || host.connectionState != .online)
            Divider()
        }
        Button {
            model.showingNetworkDiagnostics = true
        } label: {
            Label("Network Diagnostics", systemImage: "stethoscope")
        }
        Button {
            model.settingsEditsHost = host.id
            model.showingSettings = true
        } label: {
            Label("Edit Host", systemImage: "pencil")
        }
        Divider()
        if host.host.monitored {
            Button {
                Task { await model.disconnect(host) }
            } label: {
                Label("Disconnect", systemImage: "bolt.horizontal.circle")
            }
        } else {
            Button {
                Task { await model.reconnect(host) }
            } label: {
                Label("Reconnect", systemImage: "arrow.clockwise")
            }
        }
    }
}
