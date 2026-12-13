import SwiftUI
import TrikeSession

/// The first run, shown instead of the home whenever there are no hosts (`RootView`):
/// Welcome → Prepare Your Mac → Sign In to Tailscale (skipped when signed in already) → Find Your
/// Rex (Rex discovery, `DiscoveryModel`) → You're All Set. Every step offers Add a Host Manually,
/// the existing add-host form (with the system network for the Tailscale app's VPN).
struct OnboardingView: View {
    enum Step: Int, Hashable, CaseIterable {
        case welcome = 1, mac, tailscale, discover, done
    }

    @Environment(AppModel.self) private var model
    @State private var path: [Step] = []

    var body: some View {
        NavigationStack(path: $path) {
            WelcomeStep(next: { if path.isEmpty { path.append(.mac) } }, manual: addManually)
                .navigationDestination(for: Step.self) { step in
                    switch step {
                    case .welcome:
                        EmptyView()  // the stack's root, never pushed
                    case .mac:
                        MacStep(next: afterMac, manual: addManually)
                    case .tailscale:
                        TailscaleStep(
                            next: { if path.last == .tailscale { path.append(.discover) } }, manual: addManually)
                    case .discover:
                        DiscoverStep(add: add, manual: addManually)
                    case .done:
                        DoneStep(added: model.onboardingAdded, finish: { model.onboardingAdded = [] })
                    }
                }
        }
        .tint(Tokens.Palette.accent)
        .onDisappear { model.tailnet.cancelSignIn() }
        #if DEBUG
            .onAppear(perform: openDebugStep)
        #endif
    }

    /// Signed in already: straight to Find.
    private func afterMac() {
        guard path.last == .mac else { return }
        path.append(model.discovery.canSearch ? .discover : .tailscale)
    }

    /// The Find step's Add: the onboarding stays up for its last step, though the hosts are no
    /// longer empty.
    /// The names are the hosts' as added (one already added is skipped by `DiscoveryModel.add`).
    private func add(_ checked: [DiscoveredHost], ignoring unchecked: [DiscoveredHost]) {
        guard path.last == .discover, !checked.isEmpty else { return }
        let before = Set(model.hosts.map(\.id))
        model.discovery.add(checked, ignoring: unchecked)
        let added = model.hosts.filter { !before.contains($0.id) }.map(\.host.name)
        // Set in the same turn as the hosts arrive, so the home does not replace the onboarding.
        model.onboardingAdded = added
        if !added.isEmpty { path.append(.done) }
    }

    /// The add-host form, in Settings (which closes once the first host is saved).
    private func addManually() {
        model.settingsAddsHost = true
        model.showingSettings = true
    }

    #if DEBUG
        /// `TRIKE_DEBUG_SCREEN=onboarding-<n>`: that step, with the ones before it under it.
        private func openDebugStep() {
            guard let number = DebugLaunch.current.screen?.onboardingStep, path.isEmpty else { return }
            if number == Step.done.rawValue { model.onboardingAdded = ["mac-mini", "studio"] }
            path = Step.allCases.filter { $0 != .welcome && $0.rawValue <= number }
        }
    #endif
}

// MARK: steps

/// 1: what Trike is, and the setup ahead.
private struct WelcomeStep: View {
    let next: () -> Void
    let manual: () -> Void

    var body: some View {
        OnboardingPage(
            step: .welcome, systemImage: "terminal", title: Text("Welcome to Trike"),
            message: Text(
                "The terminals running in Rex on your Mac, in your hand: check on long jobs and agents, and step in when they need you."
            )
        ) {
            OnboardingCard {
                VStack(alignment: .leading, spacing: Tokens.Space.m) {
                    Text("Setup takes a couple of minutes:")
                        .font(Tokens.Font.group)
                        .foregroundStyle(Tokens.Palette.muted)
                    OnboardingIconRow(systemImage: "desktopcomputer", text: Text("Let Rex serve over Tailscale on your Mac"))
                    OnboardingIconRow(systemImage: "person.crop.circle.badge.checkmark", text: Text("Sign in to Tailscale here"))
                    OnboardingIconRow(systemImage: "magnifyingglass", text: Text("Pick your Mac from the list"))
                }
            }
        } actions: {
            Button(action: next) { OnboardingPrimaryLabel(Text("Get Started")) }
                .buttonStyle(OnboardingPrimaryButtonStyle())
            OnboardingManualButton(action: manual)
        }
        .toolbar(.hidden, for: .navigationBar)
    }
}

/// 2: the two settings on the Mac side.
private struct MacStep: View {
    let next: () -> Void
    let manual: () -> Void

    var body: some View {
        OnboardingPage(
            step: .mac, systemImage: "desktopcomputer", title: Text("Prepare Your Mac"),
            message: Text("Two one-time settings let this device reach Rex securely over your tailnet.")
        ) {
            OnboardingCard { MacSetupSteps() }
        } actions: {
            Button(action: next) { OnboardingPrimaryLabel(Text("I've Done This")) }
                .buttonStyle(OnboardingPrimaryButtonStyle())
            OnboardingManualButton(action: manual)
        }
    }
}

/// The two Mac settings (Tailscale HTTPS certificates, Rex serving over Tailscale), each with
/// where it is and why; the Find step repeats them when nothing answers.
private struct MacSetupSteps: View {
    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Space.l) {
            OnboardingSetupStep(
                number: 1, title: Text("Turn on HTTPS Certificates"),
                detail: Text("In the Tailscale admin console, open **DNS** and turn on **HTTPS Certificates**."),
                why: Text("Rex needs a certificate to serve a secure wss:// address.")
            ) {
                Link(destination: Self.adminConsole) {
                    Label("Open the Admin Console", systemImage: "arrow.up.right.square")
                        .font(Tokens.Font.detail.weight(.semibold))
                        .frame(minHeight: Tokens.Size.touch)
                        .contentShape(Rectangle())
                }
            }
            OnboardingDivider()
            OnboardingSetupStep(
                number: 2, title: Text("Serve Rex over Tailscale"),
                detail: Text(
                    "In Rex.app, open **Settings → Server → Tailscale**, turn on **Serve over Tailscale** and keep **Limit access to your Tailscale account** checked."
                ),
                why: Text("This puts Rex on your tailnet, open only to your own Tailscale account.")
            ) {
                EmptyView()
            }
        }
    }

    /// The tailnet's DNS page (HTTPS Certificates).
    private static let adminConsole = URL(string: "https://login.tailscale.com/admin/dns")!
}

/// 3: the built-in Tailscale, on and signed in. Moves on by itself once signed in.
private struct TailscaleStep: View {
    let next: () -> Void
    let manual: () -> Void
    @Environment(AppModel.self) private var model

    private var tailnet: TailnetService { model.tailnet }

    var body: some View {
        OnboardingPage(
            step: .tailscale, systemImage: "network", title: Text("Sign In to Tailscale"),
            message: Text("Trike has Tailscale built in. Sign in with the Tailscale account your Mac's Rex uses.")
        ) {
            VStack(alignment: .leading, spacing: Tokens.Space.m) {
                OnboardingCard { status }
                VStack(alignment: .leading, spacing: Tokens.Space.s) {
                    Text("Only Trike's own connections use this node; other apps and the system VPN are not affected.")
                    Text("Using the Tailscale app instead? Add your host manually with the system network.")
                }
                .font(Tokens.Font.detail)
                .foregroundStyle(Tokens.Palette.muted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, Tokens.Space.l)
            }
        } actions: {
            primary
            OnboardingManualButton(action: manual)
        }
        .onChange(of: model.discovery.canSearch) { _, signedIn in
            if signedIn { next() }
        }
        // Left before the node asked for a login: the login sheet must not pop up later.
        .onDisappear { tailnet.cancelSignIn() }
    }

    private var status: some View {
        HStack(alignment: .center, spacing: Tokens.Space.m) {
            Group {
                if busy {
                    ProgressView()
                } else {
                    Image(systemName: statusSymbol)
                        .font(Tokens.Font.title)
                        .foregroundStyle(statusColor)
                }
            }
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)  // fits the fixed frame
            .frame(width: Tokens.Size.stepNumber, height: Tokens.Size.stepNumber)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Tokens.Space.xs) {
                Text("Built-in Tailscale")
                    .font(Tokens.Font.body.weight(.semibold))
                    .foregroundStyle(Tokens.Palette.ink)
                Text(tailnet.enabled ? tailnet.phaseText : String(localized: "Off"))
                    .font(Tokens.Font.detail)
                    .foregroundStyle(statusColor)
                if case .failed(let reason) = tailnet.phase {
                    Text(verbatim: reason)
                        .font(Tokens.Font.mono)
                        .foregroundStyle(Tokens.Palette.muted)
                        .lineLimit(4)
                        .textSelection(.enabled)
                }
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var primary: some View {
        switch tailnet.phase {
        case .running:
            Button(action: next) { OnboardingPrimaryLabel(Text("Continue")) }
                .buttonStyle(OnboardingPrimaryButtonStyle())
        case .starting:
            Button {} label: { OnboardingPrimaryLabel(Text("Starting…"), busy: true) }
                .buttonStyle(OnboardingPrimaryButtonStyle())
                .disabled(true)
        case .needsLogin where tailnet.loggingIn:
            Button {} label: { OnboardingPrimaryLabel(Text("Signing In…"), busy: true) }
                .buttonStyle(OnboardingPrimaryButtonStyle())
                .disabled(true)
        case .needsLogin:
            Button { tailnet.signIn() } label: { OnboardingPrimaryLabel(Text("Sign In")) }
                .buttonStyle(OnboardingPrimaryButtonStyle())
        case .failed:
            Button { tailnet.signIn() } label: { OnboardingPrimaryLabel(Text("Try Again")) }
                .buttonStyle(OnboardingPrimaryButtonStyle())
        case .off:
            Button { tailnet.signIn() } label: { OnboardingPrimaryLabel(Text("Turn On and Sign In")) }
                .buttonStyle(OnboardingPrimaryButtonStyle())
        }
    }

    /// Starting, or the login sheet is up.
    private var busy: Bool {
        if case .starting = tailnet.phase { return true }
        return tailnet.loggingIn
    }

    private var statusSymbol: String {
        switch tailnet.phase {
        case .running: "checkmark.circle.fill"
        case .needsLogin: "person.crop.circle.badge.exclamationmark"
        case .failed: "exclamationmark.triangle.fill"
        case .off, .starting: "power.circle"
        }
    }

    private var statusColor: Color {
        switch tailnet.phase {
        case .running: Tokens.Palette.ok
        case .needsLogin: Tokens.Palette.amber
        case .failed: Tokens.Palette.danger
        case .off, .starting: Tokens.Palette.muted
        }
    }
}

/// 4: Rex discovery, results listed as they come; the servers found are checked. Nothing found:
/// the machines that did not answer, the Mac settings again, and Search Again.
private struct DiscoverStep: View {
    let add: ([DiscoveredHost], [DiscoveredHost]) -> Void
    let manual: () -> Void
    @Environment(AppModel.self) private var model
    /// The user's ticks, by MagicDNS name; a server without one is checked.
    @State private var choices: [String: Bool] = [:]

    private var discovery: DiscoveryModel { model.discovery }

    var body: some View {
        let addable = discovery.addableRexHosts
        let shown = discovery.visibleResults
        let refused = shown.filter { $0.result == .refused }
        let silent = shown.filter { $0.result == .noAnswer }
        let notFound = addable.isEmpty && !discovery.isSearching
        OnboardingPage(
            step: .discover, systemImage: "magnifyingglass", title: Text("Find Your Rex"),
            message: notFound && discovery.lastSearch != nil
                ? Text("No Rex server answered on your tailnet yet.")
                : Text("Trike looks for Rex on your own machines in your tailnet.")
        ) {
            VStack(alignment: .leading, spacing: Tokens.Space.xl) {
                if !discovery.canSearch, shown.isEmpty {
                    OnboardingCard {
                        Text("Turn on built-in Tailscale and sign in to search for Rex servers on your tailnet.")
                            .font(Tokens.Font.body)
                            .foregroundStyle(Tokens.Palette.muted)
                    }
                }
                if !addable.isEmpty || discovery.isSearching {
                    OnboardingSection(
                        header: Text("Found"),
                        footer: addable.contains(where: { !isChecked($0) })
                            ? Text("Unchecked servers won't be offered again.") : nil
                    ) {
                        ForEach(Array(addable.enumerated()), id: \.element.id) { index, host in
                            if index > 0 { OnboardingDivider() }
                            let checked = isChecked(host)
                            DiscoveryCheckRow(host: host, checked: checked) { choices[host.dnsName] = !checked }
                                .padding(.vertical, Tokens.Space.s)
                        }
                        if discovery.isSearching {
                            if !addable.isEmpty { OnboardingDivider() }
                            HStack(spacing: Tokens.Space.m) {
                                ProgressView()
                                Text("Searching…")
                                    .font(Tokens.Font.body)
                                    .foregroundStyle(Tokens.Palette.muted)
                            }
                            .frame(minHeight: Tokens.Size.touch)
                        }
                    }
                }
                if !refused.isEmpty {
                    OnboardingSection(header: Text("Can't Connect"), footer: nil) {
                        ForEach(Array(refused.enumerated()), id: \.element.id) { index, host in
                            if index > 0 { OnboardingDivider() }
                            DiscoveryInfoRow(host: host, note: Text("Only its owner can connect"), systemImage: "lock")
                                .padding(.vertical, Tokens.Space.s)
                        }
                    }
                }
                if notFound, discovery.canSearch || !shown.isEmpty {
                    if !silent.isEmpty {
                        OnboardingSection(header: Text("No Answer"), footer: nil) {
                            ForEach(Array(silent.enumerated()), id: \.element.id) { index, host in
                                if index > 0 { OnboardingDivider() }
                                DiscoveryInfoRow(
                                    host: host, note: Text("No answer — Rex may not be serving over Tailscale"),
                                    systemImage: "questionmark.circle"
                                )
                                .padding(.vertical, Tokens.Space.s)
                            }
                        }
                    }
                    OnboardingSection(header: Text("Check Your Mac"), footer: nil) {
                        MacSetupSteps()
                            .padding(.vertical, Tokens.Space.m)
                    }
                }
            }
        } actions: {
            if !discovery.canSearch, addable.isEmpty {
                signInButton
            } else if notFound {
                Button { discovery.search(reason: "onboarding, search again") } label: {
                    OnboardingPrimaryLabel(Text("Search Again"))
                }
                .buttonStyle(OnboardingPrimaryButtonStyle())
                .disabled(!discovery.canSearch)
            } else {
                let checked = addable.filter(isChecked)
                Button {
                    add(checked, addable.filter { !isChecked($0) })
                } label: {
                    OnboardingPrimaryLabel(Text("Add"))
                }
                .buttonStyle(OnboardingPrimaryButtonStyle())
                .disabled(checked.isEmpty)
            }
            OnboardingManualButton(action: manual)
        }
        .onAppear {
            // A fresh look (the user may just have changed the Mac's settings), unless the node
            // coming up started one already or one just finished.
            if let last = discovery.lastSearch, Date().timeIntervalSince(last) < Self.freshSearch { return }
            if !discovery.isSearching { discovery.search(reason: "onboarding") }
        }
        // Signed in from here (the node had stopped, or signed out): search at once.
        .onChange(of: discovery.canSearch) { _, canSearch in
            if canSearch, !discovery.isSearching { discovery.search(reason: "onboarding, signed in") }
        }
        .onDisappear { model.tailnet.cancelSignIn() }
    }

    /// A search that finished this recently is not run again when the step appears.
    private static let freshSearch: TimeInterval = 5

    /// Built-in Tailscale is off or not signed in (it stopped since the sign-in step): Sign In.
    @ViewBuilder private var signInButton: some View {
        let tailnet = model.tailnet
        if tailnet.phase == .starting || tailnet.loggingIn {
            Button {} label: { OnboardingPrimaryLabel(Text("Signing In…"), busy: true) }
                .buttonStyle(OnboardingPrimaryButtonStyle())
                .disabled(true)
        } else {
            Button { tailnet.signIn() } label: { OnboardingPrimaryLabel(Text("Sign In")) }
                .buttonStyle(OnboardingPrimaryButtonStyle())
        }
    }

    private func isChecked(_ host: DiscoveredHost) -> Bool {
        choices[host.dnsName] ?? true
    }
}

/// 5: what was added, and on to the home.
private struct DoneStep: View {
    let added: [String]
    let finish: () -> Void

    var body: some View {
        OnboardingPage(
            step: .done, systemImage: "checkmark", tint: Tokens.Palette.ok, title: Text("You're All Set"),
            message: added.isEmpty
                ? Text("Your hosts are on the home screen.") : Text("Added \(added.formatted(.list(type: .and))).")
        ) {
            OnboardingCard {
                OnboardingIconRow(
                    systemImage: "sparkle.magnifyingglass",
                    text: Text(
                        "New Rex servers on your tailnet show up at the top of the home screen. You can also search in Settings → Hosts."
                    ))
            }
        } actions: {
            Button(action: finish) { OnboardingPrimaryLabel(Text("Start Using Trike")) }
                .buttonStyle(OnboardingPrimaryButtonStyle())
        }
        .toolbar(.hidden, for: .navigationBar)
        .navigationBarBackButtonHidden()
    }
}
