import SwiftUI
import TailnetKit
import TrikeSession

/// The diagnostics as a sheet (host menu → Network Diagnostics, `TRIKE_DEBUG_SCREEN=network`).
struct NetworkDiagnosticsSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            NetworkDiagnosticsView()
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
        }
    }
}

/// Every host with its route, path, latency and last error, the built-in node's status, and
/// "Measure Again". A `.tailnet` host's path and latency come from a disco ping through the node;
/// a `.system` host's latency is a WebSocket ping's round trip on its control connection.
struct NetworkDiagnosticsView: View {
    @Environment(AppModel.self) private var model
    @State private var measuring = false

    private var tailnet: TailnetService { model.tailnet }

    var body: some View {
        Form {
            Section {
                LabeledContent("Built-in Tailscale") {
                    Text(tailnet.phaseText)
                        .foregroundStyle(tailnet.phase == .running ? Tokens.Palette.ok : Tokens.Palette.muted)
                }
                if let state = tailnet.state, state.running {
                    LabeledContent("Peers Online") {
                        Text(verbatim: "\(state.peers.filter(\.online).count)/\(state.peers.count)")
                            .font(Tokens.Font.mono)
                    }
                }
            }
            if model.hosts.isEmpty {
                Section {
                    Text("No hosts")
                        .foregroundStyle(Tokens.Palette.muted)
                }
            }
            ForEach(model.hosts) { host in
                HostDiagnosticsSection(
                    host: host, ping: tailnet.lastPing[host.id], measuring: tailnet.measuring.contains(host.id))
            }
            Section {
                Button {
                    Task { await measure() }
                } label: {
                    HStack(spacing: Tokens.Space.s) {
                        Text("Measure Again")
                        if measuring { ProgressView() }
                    }
                }
                .disabled(measuring)
            }
        }
        .navigationTitle("Network Diagnostics")
        .navigationBarTitleDisplayMode(.inline)
        .task { await measure() }
    }

    private func measure() async {
        measuring = true
        defer { measuring = false }
        let tailnet = tailnet
        await withTaskGroup(of: Void.self) { group in
            for host in model.hosts where host.host.route == .system {
                group.addTask { await host.measureRoundTrip() }
            }
            group.addTask { await tailnet.measureAll() }
        }
    }
}

private struct HostDiagnosticsSection: View {
    let host: HostModel
    let ping: TailnetService.PingRecord?
    let measuring: Bool

    var body: some View {
        Section {
            LabeledContent("Route") {
                if host.host.route == .tailnet {
                    Text("Built-in Tailscale")
                } else {
                    Text("System network")
                }
            }
            LabeledContent("Status") {
                Text(HostStateText.text(host.connectionState))
                    .foregroundStyle(HostStateText.color(host.connectionState))
            }
            if host.host.route == .tailnet {
                LabeledContent("Path") {
                    if measuring {
                        ProgressView()
                    } else if let ping = ping?.ping, ping.ok {
                        Text(PathKind.text(ping))
                            .foregroundStyle(PathKind.color(ping))
                    } else {
                        Text(verbatim: "—")
                    }
                }
            }
            LabeledContent("Latency") {
                Text(verbatim: latency ?? "—")
                    .font(Tokens.Font.mono)
            }
            if let at = ping?.at, host.host.route == .tailnet {
                LabeledContent("Measured") {
                    Text(at, style: .relative)
                }
            }
            if let error = lastError {
                VStack(alignment: .leading, spacing: Tokens.Space.xs) {
                    Text("Last Error")
                        .font(Tokens.Font.detail)
                        .foregroundStyle(Tokens.Palette.muted)
                    Text(verbatim: error)
                        .font(Tokens.Font.mono)
                        .foregroundStyle(Tokens.Palette.danger)
                        .textSelection(.enabled)
                }
            }
        } header: {
            Text(verbatim: host.host.name)
        }
    }

    private var latency: String? {
        switch host.host.route {
        case .tailnet:
            guard let ping = ping?.ping, ping.ok, let ms = ping.latencyMs else { return nil }
            return String(localized: "\(Int(ms.rounded())) ms")
        case .system:
            return host.roundTrip.map { String(localized: "\(AppModel.milliseconds($0)) ms") }
        }
    }

    /// The connection's failure, else (for a `.tailnet` host) the last ping's.
    private var lastError: String? {
        if let failure = host.listFailure { return failure }
        if host.host.route == .tailnet, let ping = ping?.ping, !ping.ok { return ping.error }
        return nil
    }
}

/// A tailnet path's kind as shown: "Direct" (green), "Peer relay" or "DERP (tok)" (amber).
enum PathKind {
    static func text(_ ping: TailnetPing) -> String {
        switch ping.path {
        case "direct": String(localized: "Direct")
        case "peer-relay": String(localized: "Peer relay")
        case "derp":
            if let region = ping.derpRegion, !region.isEmpty {
                String(localized: "DERP (\(region))")
            } else {
                String(localized: "DERP")
            }
        default: String(localized: "Unknown")
        }
    }

    static func color(_ ping: TailnetPing) -> Color {
        ping.path == "direct" ? Tokens.Palette.ok : Tokens.Palette.amber
    }
}

/// A host's connection state as a word and a status color.
enum HostStateText {
    static func text(_ state: HostModel.ConnectionState) -> String {
        switch state {
        case .online: String(localized: "Online")
        case .connecting: String(localized: "Connecting")
        case .offline: String(localized: "Offline")
        case .disconnected: String(localized: "Disconnected")
        }
    }

    static func color(_ state: HostModel.ConnectionState) -> Color {
        switch state {
        case .online: Tokens.Palette.ok
        case .connecting: Tokens.Palette.amber
        case .offline: Tokens.Palette.danger
        case .disconnected: Tokens.Palette.muted
        }
    }
}
