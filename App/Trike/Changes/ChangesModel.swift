import Observation
import SwiftUI
import TrikeClient
import TrikeSession

/// The changes view's state: git's status, diffs and recent commits for one folder on
/// the Mac, fetched by `GitChanges` (a detached shell, never a pane). Read-only: nothing here
/// changes the repository.
///
/// Every call goes through `HostModel.uploadRoute`: the host's shared control connection, attached
/// to the session (`session.attach` on every call). Attached, it owns the detached `trike-changes`
/// block it creates, which keeps another device's run (its sweep of unowned left-overs) off it.
@MainActor
@Observable
final class ChangesModel {
    enum State {
        case loading
        case loaded(ChangesSnapshot)
        case failed(ChangesError)
    }

    let host: HostModel
    let sessionID: String
    /// The pane the user came from: `list_dir` / `download_begin` / `terminal.pwd` go to it.
    let blockID: String
    /// The folder git runs in, resolved when the screen opened (the pane's working directory as
    /// the file browser found it, or the folder the Changes button was tapped in); nil when it
    /// could not be told. A refresh runs again in this same folder, even if the pane has moved on.
    let path: String?

    private(set) var state: State = .loading
    /// A refresh failed over a loaded snapshot (which stays shown): the screen tells the user.
    var refreshError: ChangesError?
    /// A load is under way (the first, or a refresh over the content shown).
    private(set) var isLoading = false
    /// Bumped by every load that brings a snapshot: the diff pages of an older one are other pages.
    private(set) var generation = 0

    init(host: HostModel, sessionID: String, blockID: String, path: String?) {
        self.host = host
        self.sessionID = sessionID
        self.blockID = blockID
        self.path = path
    }

    var hasLoaded: Bool {
        if case .loaded = state { return true }
        return false
    }

    /// The snapshot, once loaded.
    var snapshot: ChangesSnapshot? {
        if case .loaded(let snapshot) = state { return snapshot }
        return nil
    }

    /// The fixed phrase of `.failed` when the folder is not known (`path` is nil).
    nonisolated static let folderUnknown = "folder unknown"

    /// Runs git (again). The content shown stays while a refresh runs, and when it fails
    /// (`refreshError`); a first load that fails shows the error instead.
    func load() async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        if !hasLoaded { state = .loading }
        #if DEBUG
            if ChangesFixture.isActive {
                state = await ChangesFixture.state()
                generation += 1
                if hasLoaded, DebugLaunch.current.changes["refreshfail"] != nil { refreshError = .timedOut }
                return
            }
        #endif
        do {
            let cwd = try folder()
            let (control, endpoint) = try await host.uploadRoute(sessionID: sessionID)
            let snapshot = try await GitChanges.snapshot(
                cwd: cwd, sessionID: sessionID, sourceBlockID: blockID, control: control, endpoint: endpoint)
            generation += 1
            refreshError = nil
            state = .loaded(snapshot)
        } catch is CancellationError {
            // The screen went away (its task ended); the next appearance loads again.
        } catch {
            guard !Task.isCancelled else { return }
            if hasLoaded {
                refreshError = Self.changesError(error)
            } else {
                state = .failed(Self.changesError(error))
            }
        }
    }

    /// One commit's files (`git show`; a merge against its first parent), in the folder of the
    /// last load.
    func show(commit: String) async throws -> CommitChanges {
        #if DEBUG
            if ChangesFixture.isActive { return try await ChangesFixture.show(commit: commit) }
        #endif
        do {
            let cwd = try folder()
            let (control, endpoint) = try await host.uploadRoute(sessionID: sessionID)
            return try await GitChanges.show(
                commit: commit, cwd: cwd, sessionID: sessionID, sourceBlockID: blockID, control: control,
                endpoint: endpoint)
        } catch let error as CancellationError {
            throw error
        } catch {
            throw Self.changesError(error)
        }
    }

    /// `path`; without it there is nothing to run git in (the file browser already asked the pane
    /// and the lists, and the Mac's default folder would show some other repository).
    private func folder() throws -> String {
        guard let path, !path.isEmpty else { throw ChangesError.failed(Self.folderUnknown) }
        return path
    }

    static func changesError(_ error: any Error) -> ChangesError {
        if let error = error as? ChangesError { return error }
        return .failed(FileTransfer.downloadReason(for: error))
    }

    /// The full path on the Mac of a path git printed (relative to the work tree's top).
    func fullPath(_ path: String) -> String? {
        guard let top = snapshot?.root ?? self.path else { return nil }
        return FileBrowserModel.join(top, path)
    }
}

/// Routes carry the model by identity (the navigation path needs `Hashable`).
extension ChangesModel: Hashable {
    nonisolated static func == (lhs: ChangesModel, rhs: ChangesModel) -> Bool { lhs === rhs }
    nonisolated func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

// MARK: - What the screens show

/// A group of the changes list.
enum ChangeGroup: CaseIterable {
    case staged, unstaged, untracked, conflicted

    var kind: GitStatusEntry.Kind {
        switch self {
        case .staged: .staged
        case .unstaged: .unstaged
        case .untracked: .untracked
        case .conflicted: .conflicted
        }
    }

    var title: LocalizedStringKey {
        switch self {
        case .staged: "Staged"
        case .unstaged: "Unstaged"
        case .untracked: "Untracked"
        case .conflicted: "Conflicted"
        }
    }

    /// Its rows open a diff (the others open the file itself).
    var hasDiffs: Bool { self == .staged || self == .unstaged }
}

/// One row of the changes list or a commit: a file, how it changed, and its diff when there is one.
struct ChangedFile: Identifiable {
    let path: String
    let originalPath: String?
    /// git's letter: M A D R C T, "?" untracked, "U" conflicted.
    let code: Character
    let diff: FileDiff?

    var id: String { path }

    var name: String {
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        return trimmed.split(separator: "/").last.map(String.init) ?? trimmed
    }

    /// The folder part of `path`, without its trailing slash ("" at the top).
    var folder: String {
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        guard let slash = trimmed.lastIndex(of: "/") else { return "" }
        return String(trimmed[..<slash])
    }

    /// An untracked folder (git lists it with a trailing slash, not its files).
    var isFolder: Bool { path.hasSuffix("/") }

    /// The rows of one status group, each with its diff (matched by path).
    static func rows(_ group: ChangeGroup, in snapshot: ChangesSnapshot) -> [ChangedFile] {
        let diffs: [FileDiff] =
            switch group {
            case .staged: snapshot.staged
            case .unstaged: snapshot.unstaged
            default: []
            }
        var byPath: [String: FileDiff] = [:]
        for diff in diffs where byPath[diff.id] == nil { byPath[diff.id] = diff }
        return snapshot.status.entries.filter { $0.kind == group.kind }.map { entry in
            ChangedFile(
                path: entry.path, originalPath: entry.originalPath, code: entry.code, diff: byPath[entry.path])
        }
    }

    /// A commit's files, from its diff alone.
    static func rows(commit diffs: [FileDiff]) -> [ChangedFile] {
        diffs.map { diff in
            let code: Character =
                diff.oldPath == nil ? "A" : diff.newPath == nil ? "D" : diff.oldPath != diff.newPath ? "R" : "M"
            return ChangedFile(
                path: diff.id, originalPath: code == "R" ? diff.oldPath : nil, code: code, diff: diff)
        }
    }
}

/// The diff pages pushed for a row: the files of its group (or commit), opened at one of them.
/// Cheap to make (the rows are laid out by `DiffView`); equal by `key` and `start`, so a list
/// that makes it again on every update keeps the same link.
struct DiffPages: Hashable {
    /// Which list it comes from (a group of one snapshot of one model, a commit of one model).
    let key: String
    let files: [ChangedFile]
    let start: Int

    static func == (lhs: DiffPages, rhs: DiffPages) -> Bool { lhs.key == rhs.key && lhs.start == rhs.start }

    func hash(into hasher: inout Hasher) {
        hasher.combine(key)
        hasher.combine(start)
    }
}

/// A commit pushed from the list.
struct CommitPage: Hashable {
    let model: ChangesModel
    let commit: GitCommit

    static func == (lhs: CommitPage, rhs: CommitPage) -> Bool {
        lhs.model == rhs.model && lhs.commit.id == rhs.commit.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(model)
        hasher.combine(commit.id)
    }
}

/// How a git letter looks: a lettered square in its color, with a name for VoiceOver.
enum ChangeCode {
    static func symbol(_ code: Character) -> String {
        switch code {
        case "?": "plus.square.dashed"
        case "U": "exclamationmark.triangle.fill"
        case "M", "A", "D", "R", "C", "T": "\(code.lowercased()).square.fill"
        default: "square.fill"
        }
    }

    static func color(_ code: Character) -> Color {
        switch code {
        case "A", "?": Tokens.Palette.ok
        case "D", "U": Tokens.Palette.danger
        case "M": Tokens.Palette.amber
        case "R", "C": Tokens.Palette.accent
        default: Tokens.Palette.muted
        }
    }

    static func name(_ code: Character) -> String {
        switch code {
        case "M": String(localized: "Modified")
        case "A": String(localized: "Added")
        case "D": String(localized: "Deleted")
        case "R": String(localized: "Renamed")
        case "C": String(localized: "Copied")
        case "T": String(localized: "Type changed")
        case "?": String(localized: "Untracked")
        case "U": String(localized: "Conflicted")
        default: String(localized: "Changed")
        }
    }
}

/// The text for a `ChangesError` (a title and a sentence).
extension ChangesError {
    var title: LocalizedStringKey {
        switch self {
        case .notARepository: "Not a Git Repository"
        case .gitMissing: "Git Isn't Installed"
        case .directoryMissing: "Folder Not Found"
        case .timedOut: "Git Took Too Long"
        case .failed(ChangesModel.folderUnknown): "Folder Unknown"
        case .failed: "Couldn't Load Changes"
        }
    }

    var symbol: String {
        switch self {
        case .notARepository: "arrow.triangle.branch"
        case .gitMissing: "wrench.and.screwdriver"
        case .directoryMissing: "questionmark.folder"
        case .timedOut: "clock"
        case .failed(ChangesModel.folderUnknown): "questionmark.folder"
        case .failed: "exclamationmark.triangle"
        }
    }

    var message: String {
        switch self {
        case .notARepository: String(localized: "This folder isn't inside a Git repository.")
        case .gitMissing:
            String(localized: "The Mac's shell can't find git. Install the Xcode Command Line Tools on the Mac.")
        case .directoryMissing: String(localized: "It may have been moved or deleted on the Mac.")
        case .timedOut: String(localized: "The Mac didn't send the results in time.")
        case .failed(let reason):
            switch reason {
            case GitChanges.Reason.shellEnded: String(localized: "The shell on the Mac ended before git finished.")
            case GitChanges.Reason.resultsUnreadable: String(localized: "The results couldn't be read on the Mac.")
            case GitChanges.Reason.invalidCommit: String(localized: "This isn't a valid commit.")
            case GitChanges.Reason.unexpected: String(localized: "git answered something unexpected.")
            case ChangesModel.folderUnknown: String(localized: "Trike couldn't tell which folder this terminal is in.")
            default: UploadPill.localized(reason)
            }
        }
    }
}
