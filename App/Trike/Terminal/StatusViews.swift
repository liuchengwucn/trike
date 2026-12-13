import SwiftUI
import TrikeSession

extension BlockStatus {
    /// "Waiting for permission" / "Waiting for an answer" / "Waiting for a password" / "Waiting"
    /// for blocked; nil otherwise.
    var waitingLabel: String? {
        guard state == .blocked else { return nil }
        switch kind {
        case .permission?: return String(localized: "Waiting for permission")
        case .question?: return String(localized: "Waiting for an answer")
        case .auth?: return String(localized: "Waiting for a password")
        case nil: return String(localized: "Waiting")
        }
    }

    /// The state in a word or two ("Working", "Waiting for permission", "Error", "Done"); nil when
    /// idle.
    var stateLabel: String? {
        switch state {
        case .blocked: waitingLabel
        case .working: String(localized: "Working")
        case .error: String(localized: "Error")
        case .done: String(localized: "Done")
        case .idle: nil
        }
    }
}

/// What a list shows for the directory's phase: a loading row before the first load, the error
/// row on a failure, a toolbar spinner while re-syncing data already on screen.
struct ListLoadingState {
    let phase: LiveDirectory.Phase
    let loaded: Bool
    /// The last failure since the directory was last ready (`AppModel.listFailure`).
    let lastFailure: String?
    /// `AppModel.firstLoadGraceOver`: before it, a first load's failures keep the loading row.
    let graceOver: Bool

    /// "Connecting…" / "Loading…" before the first load; nil once loaded or while a failure shows.
    var loadingText: String? {
        guard !loaded, failure == nil else { return nil }
        switch phase {
        case .idle, .connecting, .failed: return String(localized: "Connecting…")
        case .syncing, .ready: return String(localized: "Loading…")
        }
    }

    /// The failure to show: the current one; before the first load also the last one while the
    /// next attempt runs (the row stays put rather than alternate with the loading row), but none
    /// during the first-load grace period.
    var failure: String? {
        if !loaded, !graceOver { return nil }
        if case .failed(let reason) = phase { return reason }
        return loaded ? nil : lastFailure
    }

    /// The error row shows a failure while the next attempt runs.
    var retrying: Bool {
        guard failure != nil else { return false }
        if case .failed = phase { return false }
        return true
    }

    /// A re-sync of lists already shown.
    var refreshing: Bool {
        guard loaded else { return false }
        return phase == .connecting || phase == .syncing
    }
}

/// The error row's wording for a failure description (`String(describing: error)`).
enum ConnectionFailureText {
    static var hint: String {
        String(localized: "Make sure the Mac is reachable over your network or tailnet and Rex is running on it.")
    }

    /// A short headline: "Couldn't make a secure connection" / "Can't reach the server" /
    /// "Connection timed out" / "Connection failed".
    static func headline(_ reason: String) -> String {
        if let code = urlErrorCode(reason) {
            switch code {
            case -1206 ... -1200, -2000: return String(localized: "Couldn't make a secure connection")
            case -1003, -1004, -1005, -1009: return String(localized: "Can't reach the server")
            case -1001: return String(localized: "Connection timed out")
            default: break
            }
        }
        // RequestTimedOut
        if reason.contains("no response in time") { return String(localized: "Connection timed out") }
        return String(localized: "Connection failed")
    }

    /// The headline when the reason is a connection failure (a URL error or a timeout), else nil
    /// (a Rex error, a closed data connection, …: the raw reason reads better).
    static func connectionHeadline(_ reason: String) -> String? {
        guard urlErrorCode(reason) != nil || reason.contains("no response in time") else { return nil }
        return headline(reason)
    }

    /// The code of an NSURLErrorDomain error in the description ("… Code=-1200 …").
    static func urlErrorCode(_ reason: String) -> Int? {
        guard let range = reason.range(of: #"NSURLErrorDomain Code=-?[0-9]+"#, options: .regularExpression) else {
            return nil
        }
        return Int(reason[range].dropFirst("NSURLErrorDomain Code=".count))
    }
}

/// The first-load row: a spinner and what it is doing.
struct LoadingRow: View {
    let text: String

    var body: some View {
        HStack(spacing: Tokens.Space.s) {
            ProgressView()
            Text(text)
                .font(Tokens.Font.body)
                .foregroundStyle(Tokens.Palette.muted)
        }
    }
}

/// The loading row or the error row (retry: pull to refresh's action), above a list's rows.
struct ListStatusRows: View {
    let state: ListLoadingState
    let retry: () -> Void

    var body: some View {
        if let failure = state.failure {
            ConnectionErrorRow(message: failure, retrying: state.retrying, retry: retry)
        } else if let text = state.loadingText {
            LoadingRow(text: text)
        }
    }
}

/// A short headline ("Couldn't make a secure connection", …) with a hint, the raw reason under
/// "Details", and a retry button (a spinner while the next attempt runs): a row at the top of a
/// host's part of the list.
struct ConnectionErrorRow: View {
    let message: String
    let retrying: Bool
    let retry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Space.s) {
            Label(ConnectionFailureText.headline(message), systemImage: "exclamationmark.triangle")
                .font(Tokens.Font.body.weight(.semibold))
                .foregroundStyle(Tokens.Palette.ink)
            Text(ConnectionFailureText.hint)
                .font(Tokens.Font.detail)
                .foregroundStyle(Tokens.Palette.muted)
            DisclosureGroup {
                Text(message)
                    .font(Tokens.Font.mono)
                    .foregroundStyle(Tokens.Palette.muted)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } label: {
                Text("Details").font(Tokens.Font.detail).foregroundStyle(Tokens.Palette.muted)
            }
            if retrying {
                HStack(spacing: Tokens.Space.s) {
                    ProgressView().controlSize(.small)
                    Text("Retrying…").font(Tokens.Font.detail).foregroundStyle(Tokens.Palette.muted)
                }
            } else {
                Button("Retry", action: retry)
                    .buttonStyle(.bordered)
            }
        }
        .padding(.vertical, Tokens.Space.xs)
    }
}
