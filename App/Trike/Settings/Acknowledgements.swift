import SwiftUI

/// Settings → Acknowledgements: the code the app is built on, then the fonts and color themes it
/// bundles, with their sources and licenses (`Licenses/LICENSES.md`, whose full text is one level
/// down and also lists the libraries and fonts inside Ghostty and Tailscale).
struct AcknowledgementsView: View {
    private struct Asset: Identifiable {
        let name: String
        let role: LocalizedStringKey
        let license: String
        let copyright: String
        let source: URL
        var id: String { name }
    }

    private static let code = [
        Asset(
            name: "Ghostty", role: "Terminal emulator", license: "MIT",
            copyright: "© 2024 Mitchell Hashimoto, Ghostty contributors",
            source: URL(string: "https://github.com/ghostty-org/ghostty")!),
        Asset(
            name: "libghostty-spm 2.2.2026120701", role: "Ghostty for Swift", license: "MIT",
            copyright: "© 2026 @Lakr233", source: URL(string: "https://github.com/Lakr233/libghostty-spm")!),
        Asset(
            name: "DisplayLink 3.0.1", role: "Frame timing for the terminal", license: "MIT",
            copyright: "© 2024 Lakr Aream", source: URL(string: "https://github.com/Lakr233/DisplayLink")!),
        Asset(
            name: "Tailscale 1.106.5", role: "Built-in Tailscale", license: "BSD 3-Clause",
            copyright: "© 2020 Tailscale Inc & contributors",
            source: URL(string: "https://github.com/tailscale/tailscale")!),
        Asset(
            name: "wireguard-go", role: "Encrypted tunnels in Tailscale", license: "MIT",
            copyright: "© 2017-2023 WireGuard LLC", source: URL(string: "https://github.com/tailscale/wireguard-go")!),
        Asset(
            name: "gVisor", role: "Network stack in Tailscale", license: "Apache License 2.0",
            copyright: "© The gVisor Authors", source: URL(string: "https://github.com/google/gvisor")!),
        Asset(
            name: "Go 1.27.5", role: "Runtime and standard library of Tailscale", license: "BSD 3-Clause",
            copyright: "© 2009 The Go Authors", source: URL(string: "https://go.dev")!),
    ]

    private static let assets = [
        Asset(
            name: "JetBrains Mono 2.304", role: "Terminal font", license: "SIL Open Font License 1.1",
            copyright: "© 2020 The JetBrains Mono Project Authors",
            source: URL(string: "https://github.com/JetBrains/JetBrainsMono")!),
        Asset(
            name: "Symbols Nerd Font Mono 3.5.1", role: "Symbols in the terminal", license: "MIT",
            copyright: "© 2014 Ryan L McIntyre", source: URL(string: "https://github.com/ryanoasis/nerd-fonts")!),
        Asset(
            name: "iTerm2-Color-Schemes", role: "Terminal color themes", license: "MIT",
            copyright: "© 2011 Mark Badolato and the theme authors",
            source: URL(string: "https://github.com/mbadolato/iTerm2-Color-Schemes")!),
    ]

    var body: some View {
        Form {
            group("Code", Self.code)
            group("Fonts and Themes", Self.assets)
            Section {
                NavigationLink("License Texts", value: SettingsView.Route.licenses)
            } footer: {
                Text("Ghostty and Tailscale include more libraries and fonts. License Texts lists each one with its license in full.")
            }
        }
        .navigationTitle("Acknowledgements")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// One section per item; the first carries the group's header.
    private func group(_ title: LocalizedStringKey, _ items: [Asset]) -> some View {
        ForEach(Array(items.enumerated()), id: \.element.id) { index, asset in
            Section {
                VStack(alignment: .leading, spacing: Tokens.Space.xs) {
                    Text(verbatim: asset.name)
                        .font(Tokens.Font.body.weight(.semibold))
                        .foregroundStyle(Tokens.Palette.ink)
                    Text(asset.role)
                        .font(Tokens.Font.detail)
                        .foregroundStyle(Tokens.Palette.muted)
                }
                .accessibilityElement(children: .combine)
                LabeledContent("License") {
                    Text(verbatim: asset.license)
                }
                Text(verbatim: asset.copyright)
                    .font(Tokens.Font.detail)
                    .foregroundStyle(Tokens.Palette.muted)
                Link(destination: asset.source) {
                    Label("Source", systemImage: "arrow.up.right.square")
                }
            } header: {
                if index == 0 { Text(title) }
            }
        }
    }
}

/// The bundled `LICENSES.md` as it is: the lists, then each license in full. About 140 KB, so it
/// is split at its `## ` headings into lazily laid-out blocks rather than one huge `Text`.
struct LicenseTextsView: View {
    private static let blocks: [String] = {
        guard let url = Bundle.main.url(forResource: "LICENSES", withExtension: "md"),
            let text = try? String(contentsOf: url, encoding: .utf8)
        else { return [] }
        var blocks: [String] = []
        var current: [Substring] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("## "), !current.isEmpty {
                blocks.append(current.joined(separator: "\n"))
                current = []
            }
            current.append(line)
        }
        if !current.isEmpty { blocks.append(current.joined(separator: "\n")) }
        return blocks
    }()

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Self.blocks.indices, id: \.self) { index in
                    Text(verbatim: Self.blocks[index])
                        .font(Tokens.Font.mono)
                        .foregroundStyle(Tokens.Palette.ink)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(Tokens.Space.l)
        }
        .background(Tokens.Palette.page)
        .navigationTitle("License Texts")
        .navigationBarTitleDisplayMode(.inline)
    }
}
