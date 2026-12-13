import SwiftUI
import TrikeSession
import UIKit
import WebKit

/// The in-app browser: a page on the Mac's own loopback, through a port forward on the
/// phone (`HostModel.forward`). The address reads `localhost:<the Mac's port>`, as on the Mac;
/// the page itself loads from `127.0.0.1:<local port>`. Nothing is kept between visits (a
/// non-persistent website data store). Back, Forward and Reload sit in the bottom bar; Done and
/// Copy Link at the top.
struct BrowserView: View {
    let target: AppModel.BrowserTarget

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var page = WebPage()
    @State private var phase: Phase = .connecting
    /// `browserOpened` was called for the forward (and `browserClosed` is owed).
    @State private var holdsForward = false
    /// The sheet went away (`release`): a forward that finishes starting after it is not held.
    @State private var closed = false
    @State private var copied = 0

    private enum Phase: Equatable {
        case connecting
        case failed(String)
        case ready
    }

    private var host: HostModel? { model.host(target.hostID) }

    var body: some View {
        NavigationStack {
            ZStack {
                WebViewHost(webView: page.webView)
                    .ignoresSafeArea(edges: .bottom)
                    .opacity(phase == .ready ? 1 : 0)
                overlay
            }
            .overlay(alignment: .top) {
                if page.isLoading, phase == .ready {
                    ProgressView(value: page.progress)
                        .progressViewStyle(.linear)
                        .tint(Tokens.Palette.accent)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbar }
            .toolbarBackground(.visible, for: .navigationBar, .bottomBar)
        }
        .sensoryFeedback(.success, trigger: copied)
        .task { await open() }
        .onDisappear(perform: release)
        .onChange(of: scenePhase) { _, phase in
            // Back from the background: a forward the grace period stopped starts again.
            if phase == .active, holdsForward, !closed { Task { await ensureForward(reload: false) } }
        }
    }

    // MARK: toolbar

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button("Done") { dismiss() }
        }
        ToolbarItem(placement: .principal) {
            Text(verbatim: address)
                .font(Tokens.Font.group)
                .foregroundStyle(Tokens.Palette.ink)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, Tokens.Space.m)
                .padding(.vertical, Tokens.Space.xs)
                .background(Capsule().fill(Tokens.Palette.key))
                .accessibilityLabel(Text("Address"))
                .accessibilityValue(Text(verbatim: address))
        }
        ToolbarItem(placement: .primaryAction) {
            Button {
                UIPasteboard.general.string = shareableLink
                copied += 1
            } label: {
                Label("Copy Link", systemImage: "link")
            }
        }
        ToolbarItemGroup(placement: .bottomBar) {
            Button {
                page.webView.goBack()
            } label: {
                Label("Back", systemImage: "chevron.backward")
            }
            .disabled(!page.canGoBack)
            Spacer()
            Button {
                page.webView.goForward()
            } label: {
                Label("Forward", systemImage: "chevron.forward")
            }
            .disabled(!page.canGoForward)
            Spacer()
            Button {
                Task { await ensureForward(reload: true) }
            } label: {
                Label("Reload", systemImage: "arrow.clockwise")
            }
            .disabled(phase == .connecting)
        }
    }

    @ViewBuilder private var overlay: some View {
        switch phase {
        case .connecting:
            ProgressView {
                Text("Connecting to port \(target.port)…")
                    .font(Tokens.Font.detail)
                    .foregroundStyle(Tokens.Palette.muted)
            }
        case .failed(let message):
            failure(message)
        case .ready:
            if let failure = page.failure { self.failure(failure) }
        }
    }

    private func failure(_ message: String) -> some View {
        ContentUnavailableView {
            Label("The page didn't load", systemImage: "exclamationmark.triangle")
        } description: {
            Text(message)
        } actions: {
            Button("Try Again") { Task { await ensureForward(reload: true) } }
                .buttonStyle(.borderedProminent)
        }
        .background(Tokens.Palette.page)
    }

    // MARK: addresses

    /// The page's address as the Mac would have it: `localhost:<remote port>/path`.
    private var address: String {
        guard let url = page.url ?? initialURL else { return "localhost:\(target.port)" }
        return Self.display(url, localPort: page.localPort, remotePort: target.port, direct: target.directURL != nil)
    }

    /// The page's link for the Mac (`http://localhost:<remote port>/path`).
    private var shareableLink: String {
        guard let url = page.url ?? initialURL else { return "\(target.scheme)://localhost:\(target.port)/" }
        guard target.directURL == nil, let local = page.localPort else { return url.absoluteString }
        return Self.remoteURL(url, localPort: local, remotePort: target.port)?.absoluteString ?? url.absoluteString
    }

    /// Where the page starts: the target's path on the local port.
    private var initialURL: URL? {
        if let direct = target.directURL { return direct }
        guard let local = page.localPort else { return nil }
        return URL(string: "\(target.scheme)://127.0.0.1:\(local)\(target.path.hasPrefix("/") ? "" : "/")\(target.path)")
    }

    /// `url` with the forward's local address put back as the Mac's: `localhost:<remote port>`.
    static func remoteURL(_ url: URL, localPort: Int, remotePort: Int) -> URL? {
        guard WebPage.isLoopback(url), url.port == localPort,
            var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return url }
        components.host = "localhost"
        components.port = remotePort
        return components.url
    }

    static func display(_ url: URL, localPort: Int?, remotePort: Int, direct: Bool) -> String {
        let shown = direct ? url : (localPort.flatMap { remoteURL(url, localPort: $0, remotePort: remotePort) } ?? url)
        var text = shown.host(percentEncoded: false) ?? ""
        if let port = shown.port { text += ":\(port)" }
        let path = shown.path(percentEncoded: false)
        if path != "/" { text += path }
        if let query = shown.query(percentEncoded: false) { text += "?" + query }
        return text
    }

    // MARK: forward

    private func open() async {
        page.remotePort = target.directURL == nil ? target.port : nil
        page.directOrigin = target.directURL
        if let direct = target.directURL {
            phase = .ready
            page.load(direct)
            return
        }
        guard await ensureForward(reload: false) else { return }
        if let url = initialURL { page.load(url) }
    }

    /// Makes sure the forward runs (starting it again if it stopped); a new local port moves the
    /// page over to it. With `reload`, the page loads again. False if the forward failed.
    @discardableResult
    private func ensureForward(reload: Bool) async -> Bool {
        if target.directURL != nil {
            if reload { page.reload() }
            return true
        }
        guard let host else {
            phase = .failed(String(localized: "Host disconnected"))
            return false
        }
        let before = page.localPort
        if before == nil || host.forwardedPort(target.port) != before { phase = .connecting }
        do {
            let local = try await host.forward(port: target.port, targetHost: target.targetHost, sessionID: target.sessionID)
            // Closed (or the task cancelled) while it started: hold nothing, so the idle stop can
            // end the forward.
            guard !Task.isCancelled, !closed else { return false }
            host.browserOpened(port: target.port, id: target.id)
            holdsForward = true
            page.localPort = local
            phase = .ready
            if let before, before != local {
                page.movePort(from: before, to: local)
            } else if reload {
                if page.url == nil, let url = initialURL { page.load(url) } else { page.reload() }
            }
            return true
        } catch is CancellationError {
            return false
        } catch {
            phase = .failed(String(localized: "Couldn't open port \(target.port): \(HostModel.describe(error))"))
            return false
        }
    }

    private func release() {
        closed = true
        page.stop()
        guard holdsForward else { return }
        holdsForward = false
        host?.browserClosed(port: target.port, id: target.id)
    }
}

/// The web view and what the browser's controls show about it, followed with key-value observing.
/// Navigations to the Mac's port on the loopback (`localhost:<remote port>`: absolute links,
/// redirects) are sent to the forward's local port instead. Any other web page (another host, or
/// another port) opens in the system browser: this is not a general web browser (`route`).
@MainActor
@Observable
final class WebPage: NSObject, WKNavigationDelegate, WKUIDelegate {
    let webView: WKWebView
    private(set) var canGoBack = false
    private(set) var canGoForward = false
    private(set) var isLoading = false
    private(set) var progress = 0.0
    private(set) var url: URL?
    /// Why the last navigation failed (a readable message); nil after a success.
    private(set) var failure: String?
    /// The forward's local port, and the Mac's port it stands for.
    var localPort: Int?
    var remotePort: Int?
    /// DEBUG direct launch (`BrowserTarget.directURL`): the page's own address, whose host and
    /// port stay in the app.
    var directOrigin: URL?
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        let view = webView
        observations = [
            view.observe(\.canGoBack, options: [.initial, .new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.canGoBack = view.canGoBack }
            },
            view.observe(\.canGoForward, options: [.initial, .new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.canGoForward = view.canGoForward }
            },
            view.observe(\.isLoading, options: [.initial, .new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.isLoading = view.isLoading }
            },
            view.observe(\.estimatedProgress, options: [.initial, .new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.progress = view.estimatedProgress }
            },
            view.observe(\.url, options: [.initial, .new]) { [weak self] view, _ in
                MainActor.assumeIsolated {
                    if let url = view.url { self?.url = url }
                }
            },
        ]
    }

    func load(_ url: URL) {
        failure = nil
        webView.load(URLRequest(url: url))
    }

    func reload() {
        failure = nil
        if webView.url == nil, let url { webView.load(URLRequest(url: url)) } else { webView.reload() }
    }

    func stop() { webView.stopLoading() }

    /// The forward came back on another local port: the current page loads from there.
    func movePort(from old: Int, to new: Int) {
        guard let current = url ?? webView.url, Self.isLoopback(current), current.port == old,
            var components = URLComponents(url: current, resolvingAgainstBaseURL: false)
        else { return }
        components.port = new
        if let moved = components.url { load(moved) }
    }

    static func isLoopback(_ url: URL) -> Bool {
        let host = (url.host(percentEncoded: false) ?? "").lowercased().trimmingCharacters(
            in: CharacterSet(charactersIn: "[]"))
        return host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "0.0.0.0"
    }

    // MARK: WKNavigationDelegate

    /// Where a main-frame (or new-window) navigation goes. The browser is not a general web
    /// browser: only the forwarded port stays in the app.
    enum Route: Equatable {
        /// Loads here as it is.
        case allow
        /// The Mac's port on its loopback: loads here from the forward's local port instead.
        case moved(URL)
        /// Any other web page: goes to the system browser (Safari).
        case outside
    }

    /// `url`'s route. In the app: the forward's local port on the loopback (`127.0.0.1:<local>`),
    /// the Mac's port (`localhost:<remote>`, moved to the local one), or (DEBUG direct launch)
    /// the direct URL's own host and port. Not http(s) (`about:blank`, `data:`, `blob:`): as it is.
    func route(_ url: URL) -> Route {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return .allow }
        if let direct = directOrigin {
            let sameHost = url.host(percentEncoded: false)?.lowercased() == direct.host(percentEncoded: false)?.lowercased()
            return sameHost && Self.port(url) == Self.port(direct) ? .allow : .outside
        }
        guard let local = localPort, Self.isLoopback(url) else { return .outside }
        if url.port == local { return .allow }
        if let remote = remotePort, url.port == remote,
            var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        {
            components.host = "127.0.0.1"
            components.port = local
            if let moved = components.url { return .moved(moved) }
        }
        return .outside
    }

    private static func port(_ url: URL) -> Int? {
        url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80)
    }

    func webView(
        _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        // Subresources and subframes load as they ask.
        guard let url = navigationAction.request.url, navigationAction.targetFrame?.isMainFrame ?? true else {
            decisionHandler(.allow)
            return
        }
        switch route(url) {
        case .allow:
            decisionHandler(.allow)
        case .moved(let moved):
            decisionHandler(.cancel)
            load(moved)
        case .outside:
            decisionHandler(.cancel)
            UIApplication.shared.open(url)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        failure = nil
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        record(error)
    }

    func webView(
        _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error
    ) {
        record(error)
    }

    private func record(_ error: any Error) {
        let error = error as NSError
        // A navigation replaced by another, or a download the view does not show.
        if error.domain == NSURLErrorDomain, error.code == NSURLErrorCancelled { return }
        if error.domain == "WebKitErrorDomain", error.code == 102 { return }
        failure = error.localizedDescription
    }

    // MARK: WKUIDelegate

    /// A link that asks for a new window (`target="_blank"`): the forwarded port opens in this
    /// one, any other web page in the system browser.
    func webView(
        _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        guard navigationAction.targetFrame == nil, let url = navigationAction.request.url else { return nil }
        switch route(url) {
        case .allow: load(url)
        case .moved(let moved): load(moved)
        case .outside: UIApplication.shared.open(url)
        }
        return nil
    }
}

/// Shows a `WKWebView` the page owns.
private struct WebViewHost: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
