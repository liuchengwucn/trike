import SwiftUI
import TrikeClient
import TrikeSession

/// The settings section listing the hosts: tap to edit, swipe to delete, Edit to reorder,
/// "Add Host", and "Search for Rex Servers" (Rex discovery on the built-in tailnet).
struct HostListSection: View {
    let add: () -> Void
    @Environment(AppModel.self) private var model
    @State private var showingDiscovery = false

    var body: some View {
        Section {
            ForEach(model.hosts) { host in
                NavigationLink(value: SettingsView.Route.host(host.id)) {
                    HostSettingsRow(host: host)
                }
            }
            .onDelete { offsets in
                for id in offsets.map({ model.hosts[$0].id }) { model.removeHost(id) }
            }
            .onMove { model.moveHosts(from: $0, to: $1) }
            Button(action: add) {
                Label("Add Host", systemImage: "plus")
            }
            Button {
                model.discovery.search(reason: "settings")
                showingDiscovery = true
            } label: {
                HStack {
                    Label("Search for Rex Servers", systemImage: "magnifyingglass")
                    Spacer(minLength: Tokens.Space.s)
                    if model.discovery.isSearching { ProgressView() }
                }
            }
        } header: {
            Text("Hosts")
        }
        .sheet(isPresented: $showingDiscovery) { DiscoverySheet() }
    }
}

private struct HostSettingsRow: View {
    let host: HostModel
    /// At the accessibility sizes the address wraps rather than lose its middle.
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Space.xs) {
            HStack(spacing: Tokens.Space.s) {
                Text(host.host.name)
                    .font(Tokens.Font.body)
                    .foregroundStyle(Tokens.Palette.ink)
                if host.isTemporary {
                    Text("Not saved")
                        .font(Tokens.Font.detail)
                        .foregroundStyle(Tokens.Palette.muted)
                }
            }
            Text(verbatim: host.host.address)
                .font(Tokens.Font.mono)
                .foregroundStyle(Tokens.Palette.muted)
                .lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
                .truncationMode(.middle)
        }
    }
}

/// A host's form: name, address (with a line saying how the app will connect), connection, and
/// Test Connection. `original` nil adds a host.
struct HostEditView: View {
    private enum TestState {
        case idle
        case testing
        case succeeded(revision: Int)
        case failed(String)
    }

    let original: Host?
    let isTemporary: Bool
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var address = ""
    @State private var route = HostRoute.system
    @State private var test = TestState.idle
    @State private var loaded = false

    private var trimmedAddress: String { address.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var parsed: ServerEndpoint? { try? ServerEndpoint(trimmedAddress) }

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $name)
                    .textInputAutocapitalization(.words)
            } header: {
                Text("Name")
            }
            Section {
                TextField("wss://<device>.<tailnet>.ts.net", text: $address)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(Tokens.Font.mono)
                    .onChange(of: address) { test = .idle }
            } header: {
                Text("Address")
            } footer: {
                VStack(alignment: .leading, spacing: Tokens.Space.xs) {
                    connectNote
                    Text(
                        "The wss:// address from Rex.app's built-in Tailscale (Settings → Server → Tailscale). This device must be signed in to the same tailnet."
                    )
                }
            }
            Section {
                Picker("Connection", selection: $route) {
                    Text("System network").tag(HostRoute.system)
                    // Offered once the node is on (kept for a host already on it, so the form
                    // shows its route).
                    if model.tailnet.enabled || route == .tailnet {
                        Text("Built-in Tailscale").tag(HostRoute.tailnet)
                    }
                }
                .onChange(of: route) { test = .idle }
            } footer: {
                if !model.tailnet.enabled {
                    Text("Set up in Tailscale settings")
                }
            }
            Section {
                Button("Test Connection", action: runTest)
                    .disabled(parsed == nil || isTesting)
                switch test {
                case .idle:
                    EmptyView()
                case .testing:
                    ProgressView()
                case .succeeded(let revision):
                    Label("Connected, api_revision \(revision)", systemImage: "checkmark.circle")
                        .foregroundStyle(Tokens.Palette.ok)
                case .failed(let reason):
                    TestFailureView(reason: reason)
                }
            }
        }
        .navigationTitle(original == nil ? Text("New Host") : Text("Edit Host"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save", action: save)
                    .disabled(parsed == nil)
            }
        }
        .onAppear {
            guard !loaded else { return }
            loaded = true
            name = original?.name ?? ""
            address = original?.address ?? "wss://"
            route = original?.route ?? .system
        }
    }

    /// How the app will connect: `wss://host:443` (encrypted), or `ws://host:port` (unencrypted,
    /// LAN only), or through the built-in tailnet node.
    @ViewBuilder private var connectNote: some View {
        if route == .tailnet {
            Text("Connects through built-in Tailscale")
        } else if let target = Self.target(trimmedAddress), parsed != nil {
            if target.secure {
                Text("Connects to \(target.display) (encrypted)")
            } else {
                Text("Connects to \(target.display) (unencrypted, LAN only)")
                    .foregroundStyle(Tokens.Palette.amber)
            }
        } else {
            Text("Enter a ws:// or wss:// address")
        }
    }

    /// `scheme://host:port` with the default port filled in.
    private static func target(_ address: String) -> (display: String, secure: Bool)? {
        guard let url = URL(string: address), let scheme = url.scheme?.lowercased(), let host = url.host,
            !host.isEmpty
        else { return nil }
        let secure = scheme == "wss"
        let port = url.port ?? (secure ? 443 : 80)
        let shownHost = host.contains(":") ? "[\(host)]" : host
        return ("\(scheme)://\(shownHost):\(port)", secure)
    }

    private var isTesting: Bool {
        if case .testing = test { return true }
        return false
    }

    /// The host as the form has it.
    private var draft: Host {
        var name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty {
            // The first label of the host name ("mac" for mac.tailnet.ts.net), or the address.
            let host = URL(string: trimmedAddress)?.host ?? trimmedAddress
            let isIP = host.contains(":") || host.allSatisfy { $0.isNumber || $0 == "." }
            name = isIP ? host : String(host.split(separator: ".").first ?? Substring(host))
        }
        return Host(
            id: original?.id ?? UUID(), name: name, address: trimmedAddress, route: route,
            monitored: original.flatMap { model.host($0.id)?.host.monitored } ?? true)
    }

    private func runTest() {
        guard parsed != nil else { return }
        let resolve = model.endpointResolver(for: draft)
        test = .testing
        Task {
            do {
                test = .succeeded(revision: try await AppModel.testConnection(to: try await resolve()))
            } catch {
                test = .failed(String(describing: error))
            }
        }
    }

    private func save() {
        guard parsed != nil else { return }
        let host = draft
        if original == nil {
            model.addHost(host)
        } else {
            model.updateHost(host)
        }
        dismiss()
    }
}

/// A failed Test Connection: the same friendly headline and hint as the list error rows, the raw
/// error under a collapsed "Details".
private struct TestFailureView: View {
    let reason: String

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Space.xs) {
            Label(ConnectionFailureText.headline(reason), systemImage: "xmark.octagon")
                .foregroundStyle(Tokens.Palette.danger)
            Text(ConnectionFailureText.hint)
                .font(Tokens.Font.detail)
                .foregroundStyle(Tokens.Palette.muted)
            DisclosureGroup {
                Text(reason)
                    .font(Tokens.Font.mono)
                    .foregroundStyle(Tokens.Palette.muted)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } label: {
                Text("Details").font(Tokens.Font.detail).foregroundStyle(Tokens.Palette.muted)
            }
        }
    }
}
