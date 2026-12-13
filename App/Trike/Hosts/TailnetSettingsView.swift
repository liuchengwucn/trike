import SwiftUI
import TailnetKit

/// Settings → Tailscale: the built-in node's switch, its name (editable while off), its status
/// (phase, tailnet, this device's addresses), Log In / Log Out, and the network diagnostics.
/// The tailnet name is shown here on screen only, never logged.
struct TailnetSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var confirmingLogout = false

    private var tailnet: TailnetService { model.tailnet }

    var body: some View {
        Form {
            Section {
                Toggle(
                    "Built-in Tailscale",
                    isOn: Binding(get: { tailnet.enabled }, set: { tailnet.setEnabled($0) }))
                LabeledContent("Node Name") {
                    TextField(
                        "Node Name",
                        text: Binding(get: { tailnet.nodeName }, set: { tailnet.nodeName = $0 })
                    )
                    .multilineTextAlignment(.trailing)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(Tokens.Font.mono)
                    .foregroundStyle(tailnet.enabled ? Tokens.Palette.muted : Tokens.Palette.ink)
                    .disabled(tailnet.enabled)
                }
            } footer: {
                Text("Only Trike's own connections use this node; other apps and the system VPN are not affected.")
            }

            if tailnet.enabled {
                statusSection
                accountSection
            }

            Section {
                NavigationLink {
                    NetworkDiagnosticsView()
                } label: {
                    Label("Network Diagnostics", systemImage: "stethoscope")
                }
            }
        }
        .navigationTitle("Tailscale")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Log out of Tailscale?", isPresented: $confirmingLogout, titleVisibility: .visible) {
            Button("Log Out", role: .destructive) {
                Task { await tailnet.logout() }
            }
        } message: {
            Text("Hosts on the built-in route go offline until you log in again.")
        }
    }

    private var statusSection: some View {
        Section {
            LabeledContent("Status") {
                HStack(spacing: Tokens.Space.s) {
                    if case .starting = tailnet.phase { ProgressView() }
                    Text(tailnet.phaseText)
                        .foregroundStyle(phaseColor)
                }
            }
            if case .failed(let reason) = tailnet.phase {
                Text(verbatim: reason)
                    .font(Tokens.Font.mono)
                    .foregroundStyle(Tokens.Palette.muted)
                    .textSelection(.enabled)
            }
            if let state = tailnet.state, state.running {
                if let name = state.tailnet {
                    LabeledContent("Tailnet") {
                        Text(verbatim: name).textSelection(.enabled)
                    }
                }
                if let name = state.selfName {
                    LabeledContent("This Device") {
                        Text(verbatim: name).font(Tokens.Font.mono).textSelection(.enabled)
                    }
                }
                if !state.selfIPs.isEmpty {
                    LabeledContent("Addresses") {
                        VStack(alignment: .trailing, spacing: Tokens.Space.xs) {
                            ForEach(state.selfIPs, id: \.self) { ip in
                                Text(verbatim: ip).font(Tokens.Font.mono).textSelection(.enabled)
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private var accountSection: some View {
        switch tailnet.phase {
        case .needsLogin:
            Section {
                Button("Log In") { tailnet.signIn() }
                    .disabled(tailnet.loggingIn)
            } footer: {
                Text("Log in with the Tailscale account that owns the Rex server.")
            }
        case .running:
            Section {
                Button("Log Out", role: .destructive) { confirmingLogout = true }
                    .disabled(tailnet.loggingOut)
            }
        case .off, .starting, .failed:
            EmptyView()
        }
    }

    private var phaseColor: Color {
        switch tailnet.phase {
        case .running: Tokens.Palette.ok
        case .needsLogin: Tokens.Palette.amber
        case .failed: Tokens.Palette.danger
        case .off, .starting: Tokens.Palette.muted
        }
    }
}
