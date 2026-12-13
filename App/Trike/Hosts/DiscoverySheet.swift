import SwiftUI
import TrikeSession

/// The found Rex servers (the home banner with several, Settings → Hosts → Search for Rex
/// Servers): a checklist of the servers not added yet (all checked, except ignored ones), then
/// the machines that refused this device or did not answer, and Search Again. Add adds the
/// checked servers and ignores the unchecked ones; with none checked it is Ignore All.
struct DiscoverySheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    /// The user's ticks, by MagicDNS name; a server without one is checked unless ignored.
    @State private var choices: [String: Bool] = [:]

    private var discovery: DiscoveryModel { model.discovery }

    var body: some View {
        let addable = discovery.addableRexHosts
        let shown = discovery.visibleResults
        let refused = shown.filter { $0.result == .refused }
        let silent = shown.filter { $0.result == .noAnswer }
        NavigationStack {
            List {
                if !discovery.canSearch, shown.isEmpty {
                    Section {
                        Text("Turn on built-in Tailscale and sign in to search for Rex servers on your tailnet.")
                            .font(Tokens.Font.body)
                            .foregroundStyle(Tokens.Palette.muted)
                    }
                }
                if !addable.isEmpty {
                    Section {
                        ForEach(addable) { host in
                            checkRow(host)
                        }
                    } header: {
                        Text("Found")
                    } footer: {
                        if addable.contains(where: { !isChecked($0) }) {
                            Text("Unchecked servers won't be offered again.")
                        }
                    }
                }
                if !refused.isEmpty {
                    Section {
                        ForEach(refused) { host in
                            infoRow(host, note: Text("Only its owner can connect"), systemImage: "lock")
                        }
                    } header: {
                        Text("Can't Connect")
                    }
                }
                if !silent.isEmpty {
                    Section {
                        ForEach(silent) { host in
                            infoRow(
                                host, note: Text("No answer — Rex may not be serving over Tailscale"),
                                systemImage: "questionmark.circle")
                        }
                    } header: {
                        Text("No Answer")
                    }
                }
                Section {
                    if discovery.isSearching {
                        HStack(spacing: Tokens.Space.s) {
                            ProgressView()
                            Text("Searching…")
                                .font(Tokens.Font.body)
                                .foregroundStyle(Tokens.Palette.muted)
                        }
                    } else {
                        if discovery.canSearch, addable.isEmpty, discovery.lastSearch != nil {
                            Text("No new Rex servers found")
                                .font(Tokens.Font.body)
                                .foregroundStyle(Tokens.Palette.muted)
                        }
                        Button("Search Again") { discovery.search(reason: "search again") }
                            .disabled(!discovery.canSearch)
                    }
                }
            }
            .navigationTitle(Text("Rex Servers"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    let checked = addable.filter(isChecked)
                    Button {
                        discovery.add(checked, ignoring: addable.filter { !isChecked($0) })
                        dismiss()
                    } label: {
                        if checked.isEmpty, !addable.isEmpty { Text("Ignore All") } else { Text("Add") }
                    }
                    .disabled(addable.isEmpty)
                }
            }
        }
    }

    private func isChecked(_ host: DiscoveredHost) -> Bool {
        choices[host.dnsName] ?? !discovery.isIgnored(host)
    }

    private func checkRow(_ host: DiscoveredHost) -> some View {
        let checked = isChecked(host)
        return DiscoveryCheckRow(host: host, checked: checked) { choices[host.dnsName] = !checked }
    }

    private func infoRow(_ host: DiscoveredHost, note: Text, systemImage: String) -> some View {
        DiscoveryInfoRow(host: host, note: note, systemImage: systemImage)
    }
}

/// A found Rex server with a check mark to tap (the sheet's checklist, the onboarding's Find step).
struct DiscoveryCheckRow: View {
    let host: DiscoveredHost
    let checked: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: Tokens.Space.m) {
                Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                    .font(Tokens.Font.body)
                    .foregroundStyle(checked ? Tokens.Palette.accent : Tokens.Palette.muted)
                    .accessibilityHidden(true)
                DiscoveredHostNames(host: host)
                Spacer(minLength: 0)
            }
            .frame(minHeight: Tokens.Size.touch)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(checked ? .isSelected : [])
    }
}

/// A machine that refused this device or did not answer, with why.
struct DiscoveryInfoRow: View {
    let host: DiscoveredHost
    let note: Text
    let systemImage: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Tokens.Space.m) {
            Image(systemName: systemImage)
                .font(Tokens.Font.body)
                .foregroundStyle(Tokens.Palette.muted)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Tokens.Space.xs) {
                DiscoveredHostNames(host: host)
                note
                    .font(Tokens.Font.detail)
                    .foregroundStyle(Tokens.Palette.muted)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// The server's name over its MagicDNS name.
struct DiscoveredHostNames: View {
    let host: DiscoveredHost

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Space.xs) {
            Text(verbatim: host.displayName)
                .font(Tokens.Font.body)
                .foregroundStyle(Tokens.Palette.ink)
            Text(verbatim: host.dnsName)
                .font(Tokens.Font.mono)
                .foregroundStyle(Tokens.Palette.muted)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}
