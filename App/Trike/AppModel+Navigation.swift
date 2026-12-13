import Foundation
import TrikeClient
import TrikeSession

/// Opening what an App Intent or a Spotlight result names.
extension AppModel {
    /// Opens what an intent or a Spotlight result names, the way the last window is
    /// reopened at launch (`whenListed`): a host shows in the home, unfolded; a session's first tab
    /// or a tab opens once the host's lists show it, and for `changes` the changes view over it.
    /// When it cannot (the host is disconnected, the lists did not load in time, the tab is gone)
    /// the home shows with the host unfolded. Sheets over the app close first; a pending reopen of
    /// the last window is dropped.
    func navigate(to target: NavigationTarget) {
        cancelRestore("a shortcut or a search result came in")
        closeSheets()
        let entity = target.entity
        guard let host = host(entity.hostID) else {
            TrikeLog.log("app", "navigation: the host is gone")
            showToast(String(localized: "Trike doesn't know this item anymore."))
            return
        }
        setCollapsed(host, false)
        guard let sessionID = entity.sessionID else {
            TrikeLog.log("app", "navigation: showing host \(host.logTag)")
            showHome(revealing: host)
            return
        }
        setCollapsed(sessionID, on: host, false)
        guard host.host.monitored else {
            TrikeLog.log("app", "navigation: \(host.logTag) is disconnected")
            showHome(revealing: host)
            return
        }
        var windowID: String?
        if case .tab(_, _, let window) = entity { windowID = window }
        TrikeLog.log(
            "app",
            "navigation: waiting for \(windowID.map { "window \(TrikeLog.short($0))" } ?? "session \(TrikeLog.short(sessionID))")")
        whenListed(
            on: host, kind: "opening a shortcut's target", aborted: "navigation: the selection or the host changed",
            find: { host in
                if let windowID { return host.window(windowID, in: sessionID) }
                return host.windows(in: sessionID).first
            },
            found: { [weak self] window, host in
                guard let self else { return }
                TrikeLog.log("app", target.changes ? "navigation: opening the window and its changes" : "navigation: opening the window")
                reveal(window, on: host)
                if target.changes { openChangesSoon(window, on: host) }
            },
            missed: { [weak self] loaded, host in
                guard let self else { return }
                TrikeLog.log("app", loaded ? "navigation: the window is gone" : "navigation: lists not loaded in time")
                showHome(revealing: host)
                if !loaded {
                    showToast(String(localized: "Couldn't load \(host.host.name) in time."))
                } else if windowID != nil {
                    showToast(String(localized: "That tab is no longer open."))
                } else {
                    showToast(String(localized: "That session is no longer open."))
                }
            })
    }

    /// The home with `host` in view (on iPhone back from the terminal page).
    private func showHome(revealing host: HostModel) {
        homeRequest = HomeRequest(hostID: host.id)
    }

    /// `homeRequest`, once per view (`taker`): a view that appears later, or again, does not act on
    /// one it has acted on.
    func takeHomeRequest(_ taker: String) -> HomeRequest? {
        guard let request = homeRequest, homeRequestsTaken[taker] != request.id else { return nil }
        homeRequestsTaken[taker] = request.id
        return request
    }

    /// The app-wide sheets, so what a shortcut opens is not hidden under one.
    private func closeSheets() {
        showingSettings = false
        showingActivity = false
        showingPalette = false
        showingNetworkDiagnostics = false
        showingDiscovery = false
        browsing = nil
        browsingFiles = nil
    }

    /// The changes view over `window`, for its focused pane (the page's focus, else Rex's), once
    /// the page has settled: a presentation during its push is dropped, so it waits a moment, waits
    /// while something else is presented, and tries again if the sheet did not show. Not if the
    /// user left the window meanwhile.
    private func openChangesSoon(_ window: WindowSummary, on host: HostModel) {
        let opened = Selection(hostID: host.id, sessionID: window.sessionID, windowID: window.id)
        Task { [weak self, weak host] in
            try? await Task.sleep(for: .milliseconds(600))
            for _ in 0..<Self.changesAttempts {
                guard let self, let host, selection == opened else { return }
                if browsingFiles == nil, !Self.isPresenting {
                    var blockID: String?
                    if activeWindowHostID == host.id, activeWindow?.windowID == window.id {
                        blockID = activeWindow?.focusedPane
                    }
                    let current = host.window(window.id, in: window.sessionID)
                    guard let blockID = blockID ?? current?.focusedPane?.id else { return }
                    let target = FilesTarget(
                        hostID: host.id, sessionID: window.sessionID, blockID: blockID, start: .changes)
                    browsingFiles = target
                    try? await Task.sleep(for: .milliseconds(700))
                    // Shown (or already closed by the user): done. Dropped: try again.
                    guard browsingFiles == target, !Self.isPresenting else { return }
                    browsingFiles = nil
                    TrikeLog.log("app", "navigation: the changes view did not show, trying again")
                }
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
    }

    /// How many times `openChangesSoon` looks (about 5 s in all).
    static let changesAttempts = 6
}
