import SwiftUI

/// The root settings sheet: the hosts, built-in Tailscale, appearance, the key bar, keep-screen-on,
/// uploads, diagnostics, acknowledgements, About (the privacy lines, the repository, the license)
/// and the version.
/// The onboarding's Add a Host Manually opens it on the add-host form; opened without hosts, it
/// closes once a host is saved. A host header's Edit Host opens on that host's form.
struct SettingsView: View {
    enum Route: Hashable {
        case host(UUID)
        case newHost
        case tailscale
        case keyBar
        case appearance
        /// The dark (or light) theme's gallery.
        case theme(dark: Bool)
        case acknowledgements
        /// The license texts in full.
        case licenses
        case diagnostics
        /// Diagnostics → View Report.
        case diagnosticsReport
    }

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var path: [Route] = []
    /// Opened without hosts: saving the first one closes the sheet.
    @State private var startedEmpty = false
    @AppStorage(Attachments.convertHEICKey) private var convertHEIC = true
    @AppStorage(TerminalPage.shrinkOnKeyboardKey) private var shrinkOnKeyboard = false

    var body: some View {
        @Bindable var model = model
        NavigationStack(path: $path) {
            Form {
                HostListSection(add: { path.append(.newHost) })
                Section {
                    NavigationLink(value: Route.tailscale) {
                        LabeledContent("Tailscale") {
                            Text(model.tailnet.enabled ? model.tailnet.phaseText : String(localized: "Off"))
                        }
                    }
                }
                Section {
                    NavigationLink(value: Route.appearance) {
                        LabeledContent("Appearance") {
                            Text(model.appearance.colors == .library ? "Theme Library" : "Follow Mac")
                        }
                    }
                }
                Section {
                    NavigationLink(value: Route.keyBar) {
                        Text("Key Bar")
                    }
                    Toggle("Shrink terminal when the keyboard shows", isOn: $shrinkOnKeyboard)
                } header: {
                    Text("Keyboard")
                } footer: {
                    if shrinkOnKeyboard {
                        Text("The terminal is resized to the space above the keyboard, on the Mac too.")
                    } else {
                        Text(
                            "The terminal keeps its size and slides up so the cursor stays above the keyboard; the Mac's pane doesn't change."
                        )
                    }
                }
                Section {
                    Toggle("Keep Screen On in Terminal", isOn: $model.keepScreenOn)
                } footer: {
                    Text("The screen doesn't auto-lock while a terminal is open.")
                }
                Section {
                    Toggle("Convert HEIC to JPEG", isOn: $convertHEIC)
                } header: {
                    Text("Uploads")
                } footer: {
                    Text("Photos in HEIC go to the Mac as JPEG, which more programs can read.")
                }
                Section {
                    NavigationLink(value: Route.diagnostics) {
                        LabeledContent("Diagnostics") {
                            if DiagnosticsRecorder.shared.isRecording { Text("Recording") }
                        }
                    }
                    NavigationLink("Acknowledgements", value: Route.acknowledgements)
                }
                Section {
                    ForEach(Self.privacy, id: \.symbol) { line in
                        Label(line.text, systemImage: line.symbol)
                    }
                    Link(destination: Self.repositoryURL) {
                        Label("Source Code on GitHub", systemImage: "arrow.up.right.square")
                    }
                    Link(destination: Self.licenseURL) {
                        LabeledContent("License") { Text(verbatim: "MIT") }
                    }
                } header: {
                    Text("About")
                } footer: {
                    Text("Trike is not affiliated with Superlogical, the maker of Rex.")
                }
                Section {
                } footer: {
                    Text(verbatim: Self.version)
                        .font(Tokens.Font.detail)
                        .foregroundStyle(Tokens.Palette.muted)
                        .frame(maxWidth: .infinity)
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .host(let id):
                    if let host = model.host(id) {
                        HostEditView(original: host.host, isTemporary: host.isTemporary)
                    }
                case .newHost:
                    HostEditView(original: nil, isTemporary: false)
                case .tailscale:
                    TailnetSettingsView()
                case .keyBar:
                    KeyBarEditorView()
                case .appearance:
                    AppearanceSettingsView()
                case .theme(let dark):
                    ThemeGallery(dark: dark)
                case .acknowledgements:
                    AcknowledgementsView()
                case .licenses:
                    LicenseTextsView()
                case .diagnostics:
                    DiagnosticsView()
                case .diagnosticsReport:
                    ReportPreview()
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    EditButton()
                        .disabled(model.hosts.count < 2)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onAppear {
            startedEmpty = model.hosts.isEmpty
            if model.settingsAddsHost {
                model.settingsAddsHost = false
                path = [.newHost]
            } else if let id = model.settingsEditsHost {
                model.settingsEditsHost = nil
                path = [.host(id)]
            }
            #if DEBUG
                if DebugLaunch.current.screen == .tailscale, !startedEmpty { path = [.tailscale] }
                if DebugLaunch.current.screen == .keybarEditor, !startedEmpty { path = [.keyBar] }
                if DebugLaunch.current.screen == .diagnostics, !startedEmpty {
                    path = DebugLaunch.current.diagnosticsReport ? [.diagnostics, .diagnosticsReport] : [.diagnostics]
                }
                if DebugLaunch.current.screen == .appearance, !startedEmpty {
                    path = [.appearance]
                    switch DebugLaunch.current.appearancePage {
                    case "dark": path.append(.theme(dark: true))
                    case "light": path.append(.theme(dark: false))
                    case "acknowledgements": path = [.acknowledgements]
                    case "licenses": path = [.acknowledgements, .licenses]
                    default: break
                    }
                }
            #endif
        }
        .onChange(of: model.hosts.isEmpty) { wasEmpty, isEmpty in
            if wasEmpty, !isEmpty, startedEmpty { dismiss() }
        }
    }

    /// The public repository, in one place (the READMEs carry it too).
    static let repositoryURL = URL(string: "https://github.com/liuchengwucn/trike")!
    static let licenseURL = repositoryURL.appending(path: "blob/main/LICENSE")

    /// About's privacy lines (the README and the App Store description say the same).
    private static let privacy: [(text: LocalizedStringKey, symbol: String)] = [
        ("Open source (MIT)", "chevron.left.forwardslash.chevron.right"),
        ("No telemetry, no account", "eye.slash"),
        ("Talks only to your own Rex servers and tailnet devices", "desktopcomputer"),
        ("Built-in Tailscale never uploads logs", "icloud.slash"),
        ("Speech is recognized on this device", "waveform"),
    ]

    /// "Trike 0.1.0 (1)"
    private static var version: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "Trike \(version) (\(build))"
    }
}
