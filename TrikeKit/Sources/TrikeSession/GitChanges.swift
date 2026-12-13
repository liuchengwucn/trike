import Foundation
import Synchronization
import TrikeClient
import TrikeProtocol

/// What `GitChanges.snapshot` brings back.
public struct ChangesSnapshot: Sendable {
    /// The work tree's top directory (`git rev-parse --show-toplevel`), to show which repository
    /// this is; nil if git did not say.
    public var root: String?
    public var status: GitStatus
    public var unstaged: [FileDiff]
    public var staged: [FileDiff]
    public var commits: [GitCommit]
    /// A diff hit the 5 MB cap (its last file may be cut short).
    public var truncated: Bool

    public init(
        root: String?, status: GitStatus, unstaged: [FileDiff], staged: [FileDiff], commits: [GitCommit],
        truncated: Bool
    ) {
        self.root = root
        self.status = status
        self.unstaged = unstaged
        self.staged = staged
        self.commits = commits
        self.truncated = truncated
    }
}

/// What `GitChanges.show` brings back: one commit's files.
public struct CommitChanges: Sendable {
    public var files: [FileDiff]
    /// The diff hit the 5 MB cap (its last file may be cut short).
    public var truncated: Bool

    public init(files: [FileDiff], truncated: Bool) {
        self.files = files
        self.truncated = truncated
    }
}

public enum ChangesError: Error, Sendable, Equatable {
    /// The directory is not in a git work tree.
    case notARepository
    /// The Mac has no `git` on the shell's PATH.
    case gitMissing
    /// The directory no longer exists on the Mac (or can't be listed).
    case directoryMissing
    /// The results did not appear in time.
    case timedOut
    /// Anything else, with a readable reason (`FileTransfer.downloadReason`) or a fixed phrase.
    case failed(String)
}

/// Runs git on the Mac without touching any pane: a detached shell block (in no window, so the
/// desktop shows nothing) types one line that writes the results to files under
/// `/tmp/trike-changes/<uuid>`, and those come back with `list_dir` / `download_begin` through the
/// pane the user is looking at. The detached block is closed afterwards.
public enum GitChanges {
    public static let shellFlavor = "com.superlogical.terminal.shell"
    public static let blockLabel = "trike-changes"
    public static let processMethod = "com.superlogical.terminal.process"
    public static let writeMethod = "com.superlogical.terminal.write"
    /// The biggest diff file kept: `head -c` cuts there.
    public static let diffCap = 5_000_000
    static let baseDirectory = "/tmp/trike-changes"

    /// The waits of one run (tests shorten them).
    struct Timing: Sendable {
        var readyPoll: Duration = .milliseconds(150)
        var readyLimit: Duration = .seconds(3)
        var donePoll: Duration = .milliseconds(300)
        var doneLimit: Duration = .seconds(20)
        /// How often (in polls) the detached block is checked for having ended without results.
        var liveCheckEvery = 5
        /// The whole run, from the sweep to the last download.
        var overall: Duration = .seconds(45)
        /// The longest the caller waits for a `block.close` (it goes on in the background).
        var cleanupWait: Duration = .seconds(2)
    }

    /// Fixed phrases for `.failed`.
    public enum Reason {
        public static let invalidCommit = "invalid commit id"
        /// The result directory exists but cannot be read, or is not a directory.
        public static let resultsUnreadable = "The results could not be read"
        /// The shell ended without writing its results.
        public static let shellEnded = "git ended without results"
        /// The error file held something other than the known words.
        public static let unexpected = "unexpected"
    }

    /// Runs git in a detached shell at `cwd` and downloads the results. `sourceBlockID` is the
    /// pane the user is looking at: `list_dir` / `download_begin` go to it. `endpoint` is where
    /// the bytes.v1 streams connect (as for `FileTransfer.stream`). `control` must be attached to
    /// the session: then it owns the detached block, which keeps another run's sweep off it.
    /// Throws `ChangesError` or `CancellationError`; a cancelled or timed-out run returns at once
    /// and closes its block in the background.
    public static func snapshot(
        cwd: String, sessionID: String, sourceBlockID: String,
        control: any ControlTransport, endpoint: ServerEndpoint
    ) async throws -> ChangesSnapshot {
        try await snapshot(
            cwd: cwd, sessionID: sessionID, sourceBlockID: sourceBlockID, control: control, endpoint: endpoint,
            timing: Timing(), makeStream: { BytesClient(endpoint: $0) })
    }

    /// `snapshot` with the waits and the streams given (tests).
    static func snapshot(
        cwd: String, sessionID: String, sourceBlockID: String, control: any ControlTransport,
        endpoint: ServerEndpoint, timing: Timing, makeStream: @escaping BytesStreamFactory
    ) async throws -> ChangesSnapshot {
        let files = try await run(
            commands: snapshotCommands, wanted: ["root", "status", "unstaged", "staged", "log"],
            cwd: cwd, sessionID: sessionID, sourceBlockID: sourceBlockID, control: control, endpoint: endpoint,
            timing: timing, makeStream: makeStream)
        let unstaged = files["unstaged"] ?? Data()
        let staged = files["staged"] ?? Data()
        let root = files["root"].map { GitParse.decode($0).trimmingCharacters(in: .newlines) }
        return ChangesSnapshot(
            root: root?.isEmpty == false ? root : nil,
            status: GitParse.status(porcelainV2Z: files["status"] ?? Data()),
            unstaged: GitParse.diff(unstaged), staged: GitParse.diff(staged),
            commits: GitParse.log(files["log"] ?? Data()),
            truncated: unstaged.count >= diffCap || staged.count >= diffCap)
    }

    /// One commit's diff (`git show`; a merge against its first parent), the same way. `commit`
    /// is a lowercase hex hash, 7 to 64 digits.
    public static func show(
        commit: String, cwd: String, sessionID: String, sourceBlockID: String,
        control: any ControlTransport, endpoint: ServerEndpoint
    ) async throws -> CommitChanges {
        try await show(
            commit: commit, cwd: cwd, sessionID: sessionID, sourceBlockID: sourceBlockID, control: control,
            endpoint: endpoint, timing: Timing(), makeStream: { BytesClient(endpoint: $0) })
    }

    /// `show` with the waits and the streams given (tests).
    static func show(
        commit: String, cwd: String, sessionID: String, sourceBlockID: String, control: any ControlTransport,
        endpoint: ServerEndpoint, timing: Timing, makeStream: @escaping BytesStreamFactory
    ) async throws -> CommitChanges {
        guard isCommitID(commit) else { throw ChangesError.failed(Reason.invalidCommit) }
        let files = try await run(
            commands: showCommands(commit), wanted: ["show"], cwd: cwd, sessionID: sessionID,
            sourceBlockID: sourceBlockID, control: control, endpoint: endpoint, timing: timing,
            makeStream: makeStream)
        let diff = files["show"] ?? Data()
        return CommitChanges(files: GitParse.diff(diff), truncated: diff.count >= diffCap)
    }

    /// 7 to 64 bytes of 0-9 / a-f (bytes, so a combining mark can't hide in a Character).
    static func isCommitID(_ text: String) -> Bool {
        (7...64).contains(text.utf8.count)
            && text.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }

    // MARK: the typed line

    /// The `else` branch for a snapshot: the top directory, status, both diffs (capped) and the
    /// last 30 commits. `$g` and `$o` come from `line`.
    static let snapshotCommands =
        "git rev-parse --show-toplevel >$d/root;git status --porcelain=v2 -z --branch >$d/status;"
        + "$g diff $o|head -c \(diffCap) >$d/unstaged;$g diff --cached $o|head -c \(diffCap) >$d/staged;"
        + "$g log -n 30 --format=%H%x1f%an%x1f%at%x1f%s%x1e >$d/log 2>/dev/null;"

    /// The `else` branch for one commit (a merge against its first parent; plain `git show`
    /// would print a combined diff). `sha` must have passed `isCommitID`.
    static func showCommands(_ sha: String) -> String {
        "$g show $o --diff-merges=first-parent --format= \(sha)|head -c \(diffCap) >$d/show;"
    }

    /// The one line typed into the detached shell. It starts with a space (kept out of history
    /// by shells that ignore such lines) and replaces the shell with POSIX sh, whatever the user's
    /// shell is. `id` is a lowercase UUID, so `$d` needs no quotes. Old result directories (over
    /// 10 minutes) are removed first. git takes no optional locks (it never writes the index
    /// while an agent works in the repo); `$g` turns off path quoting and log signatures, `$o`
    /// keeps diffs parseable whatever the user's config says.
    static func line(id: String, commands: String) -> String {
        " exec /bin/sh -c 'umask 077;find \(baseDirectory) -mindepth 1 -maxdepth 1 -mmin +10 -exec rm -rf {} + 2>/dev/null;"
            + "d=\(baseDirectory)/\(id);mkdir -p $d||exit;"
            + "if ! command -v git >/dev/null;then echo nogit >$d/error;"
            + "elif ! git rev-parse --git-dir >/dev/null 2>&1;then echo norepo >$d/error;"
            + "else export GIT_OPTIONAL_LOCKS=0;g=\"git -c core.quotepath=off -c log.showSignature=false\";"
            + "o=\"--no-color --no-ext-diff --no-relative --submodule=short -M --src-prefix=a/ --dst-prefix=b/\";"
            + "\(commands)fi;touch $d/done'\r"
    }

    // MARK: the run

    /// Runs `work` in its own task, raced against `timing.overall` and the caller's cancellation:
    /// either returns at once, and `work` closes its block in the background.
    static func run(
        commands: String, wanted: [String], cwd: String, sessionID: String, sourceBlockID: String,
        control: any ControlTransport, endpoint: ServerEndpoint, timing: Timing,
        makeStream: @escaping BytesStreamFactory
    ) async throws -> [String: Data] {
        let outcome = OneShot<[String: Data]>()
        let body = Task {
            do {
                outcome.finish(
                    .success(
                        try await work(
                            commands: commands, wanted: wanted, cwd: cwd, sessionID: sessionID,
                            sourceBlockID: sourceBlockID, control: control, endpoint: endpoint, timing: timing,
                            makeStream: makeStream)))
            } catch {
                outcome.finish(.failure(error))
            }
        }
        let timer = Task {
            try? await Task.sleep(for: timing.overall)
            guard !Task.isCancelled else { return }
            TrikeLog.log("changes", "no results after \(timing.overall)")
            outcome.finish(.failure(ChangesError.timedOut))
            body.cancel()
        }
        defer { timer.cancel() }
        do {
            return try await withTaskCancellationHandler {
                try await outcome.value()
            } onCancel: {
                outcome.finish(.failure(CancellationError()))
                body.cancel()
            }
        } catch let error as ChangesError {
            throw error
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            if error is RequestTimedOut { throw ChangesError.timedOut }
            TrikeLog.log("changes", "failed: \(TrikeLog.describe(error))")
            throw ChangesError.failed(FileTransfer.downloadReason(for: error))
        }
    }

    private static func work(
        commands: String, wanted: [String], cwd: String, sessionID: String, sourceBlockID: String,
        control: any ControlTransport, endpoint: ServerEndpoint, timing: Timing,
        makeStream: @escaping BytesStreamFactory
    ) async throws -> [String: Data] {
        await sweepOrphans(sessionID: sessionID, control: control, timing: timing)
        // A shell given a directory that is gone starts somewhere else (and would show another
        // repository): the directory must exist first.
        let check = try await control.blockRequest(
            sessionID: sessionID, blockID: sourceBlockID, method: FileTransfer.listDir,
            args: ["path": .string(cwd), "limit": 1])
        guard check["status"]?.stringValue == "ok" else {
            TrikeLog.log("changes", "directory status \(check["status"]?.stringValue ?? "-")")
            throw ChangesError.directoryMissing
        }
        try Task.checkCancellation()
        // Not cancelled with the caller: once the server makes the block, its ID comes back and
        // the block is closed.
        let block = try await Task { try await createBlock(cwd: cwd, sessionID: sessionID, control: control) }.value
        do {
            let files = try await collect(
                id: UUID().uuidString.lowercased(), commands: commands, wanted: wanted, block: block,
                sessionID: sessionID, sourceBlockID: sourceBlockID, control: control, endpoint: endpoint,
                timing: timing, makeStream: makeStream)
            await closeBlock(block, sessionID: sessionID, control: control, timing: timing)
            return files
        } catch {
            await closeBlock(block, sessionID: sessionID, control: control, timing: timing)
            throw error
        }
    }

    /// Closes `trike-changes` shells in the session that nobody owns: left by a run whose
    /// connection ended before it could close its block. A running one is owned by its
    /// (attached) connection. Best-effort.
    private static func sweepOrphans(sessionID: String, control: any ControlTransport, timing: Timing) async {
        guard let list = try? await control.request("session.list_blocks", ["session_id": .string(sessionID)]) else {
            return
        }
        for block in list["blocks"]?.arrayValue ?? [] {
            guard let id = block["block_id"]?.stringValue,
                block["flavor"]?.stringValue == shellFlavor,
                block["label"]?.stringValue == blockLabel,
                block["placement"]?.stringValue == "detached",
                block["owner"]?.stringValue == nil
            else { continue }
            TrikeLog.log("changes", "closing a left-over shell \(TrikeLog.short(id))")
            await closeBlock(id, sessionID: sessionID, control: control, timing: timing)
        }
    }

    private static func createBlock(cwd: String, sessionID: String, control: any ControlTransport) async throws -> String {
        let result = try await control.request(
            "session.new_block",
            [
                "session_id": .string(sessionID), "flavor": .string(shellFlavor),
                "options": ["cwd": .string(cwd)], "label": .string(blockLabel),
            ])
        guard let id = result["block_id"]?.stringValue, !id.isEmpty else {
            throw ProtocolViolation("session.new_block returned no block")
        }
        TrikeLog.log("changes", "detached shell \(TrikeLog.short(id)) created")
        return id
    }

    /// Closes a detached block (gone already is fine), waiting at most `timing.cleanupWait`;
    /// the close goes on in the background, even when the caller was cancelled.
    private static func closeBlock(
        _ block: String, sessionID: String, control: any ControlTransport, timing: Timing
    ) async {
        await Tunnel.wait(atMost: timing.cleanupWait) {
            do {
                _ = try await control.request(
                    "block.close", ["session_id": .string(sessionID), "block_id": .string(block), "undoable": false])
            } catch let rex as RexError where rex.code == "not_found" {
            } catch {
                TrikeLog.log("changes", "closing \(TrikeLog.short(block)) failed: \(TrikeLog.describe(error))")
            }
        }
    }

    private static func collect(
        id: String, commands: String, wanted: [String], block: String, sessionID: String, sourceBlockID: String,
        control: any ControlTransport, endpoint: ServerEndpoint, timing: Timing,
        makeStream: @escaping BytesStreamFactory
    ) async throws -> [String: Data] {
        let clock = ContinuousClock()
        let start = clock.now
        await waitUntilReady(block: block, sessionID: sessionID, control: control, timing: timing)
        try Task.checkCancellation()
        let ready = clock.now
        _ = try await control.blockRequest(
            sessionID: sessionID, blockID: block, method: writeMethod,
            args: ["data": .string(line(id: id, commands: commands))])

        let directory = "\(baseDirectory)/\(id)"
        var names: Set<String> = []
        var polls = 0
        while true {
            let listing = try await FileTransfer.list(
                path: directory, sessionID: sessionID, blockID: sourceBlockID, control: control)
            names = Set(listing.entries.map(\.name))
            if names.contains("done") { break }
            if listing.status == "denied" || listing.status == "not_dir" {
                TrikeLog.log("changes", "result directory: \(listing.status)")
                throw ChangesError.failed(Reason.resultsUnreadable)
            }
            polls += 1
            if polls % timing.liveCheckEvery == 0, await isGone(block, sessionID: sessionID, control: control) {
                // It may have written `done` just before it ended: one last look.
                let last = try await FileTransfer.list(
                    path: directory, sessionID: sessionID, blockID: sourceBlockID, control: control)
                names = Set(last.entries.map(\.name))
                if names.contains("done") { break }
                TrikeLog.log("changes", "the shell ended without results")
                throw ChangesError.failed(Reason.shellEnded)
            }
            guard clock.now - ready < timing.doneLimit else {
                TrikeLog.log("changes", "no results after \(timing.doneLimit)")
                throw ChangesError.timedOut
            }
            try await Task.sleep(for: timing.donePoll)
        }
        let done = clock.now
        if names.contains("error") {
            let error = try await download(
                "\(directory)/error", sessionID: sessionID, blockID: sourceBlockID, control: control,
                endpoint: endpoint, makeStream: makeStream)
            switch GitParse.decode(error).trimmingCharacters(in: .whitespacesAndNewlines) {
            case "nogit":
                TrikeLog.log("changes", "git refused: nogit")
                throw ChangesError.gitMissing
            case "norepo":
                TrikeLog.log("changes", "git refused: norepo")
                throw ChangesError.notARepository
            default:
                TrikeLog.log("changes", "git refused: unexpected")
                throw ChangesError.failed(Reason.unexpected)
            }
        }
        var files: [String: Data] = [:]
        for name in wanted where names.contains(name) {
            files[name] = try await download(
                "\(directory)/\(name)", sessionID: sessionID, blockID: sourceBlockID, control: control,
                endpoint: endpoint, makeStream: makeStream)
        }
        TrikeLog.log(
            "changes",
            "ready after \(ready - start), results after \(done - ready), downloaded after \(clock.now - done): \(files.values.reduce(0) { $0 + $1.count }) bytes")
        return files
    }

    /// The detached block has ended (the server no longer knows it).
    private static func isGone(_ block: String, sessionID: String, control: any ControlTransport) async -> Bool {
        do {
            _ = try await control.blockRequest(sessionID: sessionID, blockID: block, method: processMethod, args: [:])
            return false
        } catch let rex as RexError {
            return rex.code == "not_found"
        } catch {
            return false
        }
    }

    /// Waits until the shell sits at its prompt (`isAtPrompt`), at most `timing.readyLimit`; then
    /// the line is typed anyway (the tty keeps it). Returns early when cancelled.
    private static func waitUntilReady(
        block: String, sessionID: String, control: any ControlTransport, timing: Timing
    ) async {
        let clock = ContinuousClock()
        let start = clock.now
        var logged = false
        while clock.now - start < timing.readyLimit {
            if let result = try? await control.blockRequest(
                sessionID: sessionID, blockID: block, method: processMethod, args: [:])
            {
                if !logged {
                    // Names only: never a path or a cwd.
                    let foreground = result["foreground"]?["name"]?.stringValue ?? "-"
                    let child = result["child"]?["name"]?.stringValue ?? "-"
                    TrikeLog.detail(
                        "changes",
                        "process: child \(child), foreground \(foreground), \(result["ancestors"]?.arrayValue?.count ?? 0) ancestor(s)")
                    logged = true
                }
                if isAtPrompt(result) {
                    TrikeLog.detail("changes", "shell ready after \(clock.now - start)")
                    return
                }
            }
            if Task.isCancelled { return }
            try? await Task.sleep(for: timing.readyPoll)
        }
        TrikeLog.log("changes", "shell not seen at its prompt after \(timing.readyLimit); typing anyway")
    }

    /// A `terminal.process` result whose foreground is the terminal's shell at its prompt: no
    /// exit yet, a foreground other than `login`, and either the foreground is the terminal's
    /// child or `ancestors` holds only the child (`login` on macOS).
    static func isAtPrompt(_ result: JSONValue) -> Bool {
        if case .object? = result["last_exit"] { return false }
        guard let foreground = result["foreground"], let pid = foreground["pid"]?.intValue,
            let name = foreground["name"]?.stringValue, name != "login"
        else { return false }
        if result["child"]?["pid"]?.intValue == pid { return true }
        guard let ancestors = result["ancestors"]?.arrayValue else { return false }
        return ancestors.count == 1 && ancestors[0]["pid"]?.intValue == result["child"]?["pid"]?.intValue
    }

    /// One result file, whole, through the source block.
    private static func download(
        _ path: String, sessionID: String, blockID: String, control: any ControlTransport, endpoint: ServerEndpoint,
        makeStream: @escaping BytesStreamFactory
    ) async throws -> Data {
        let (info, ticket) = try await FileTransfer.beginDownload(
            path: path, ifNoneMatch: nil, sessionID: sessionID, blockID: blockID, control: control)
        guard let ticket else { throw ProtocolViolation("download_begin returned no ticket") }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("trike-changes-\(UUID().uuidString.lowercased())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appendingPathComponent("result")
        try await FileTransfer.stream(
            ticket: ticket, size: info.size, to: destination, endpoint: endpoint, makeStream: makeStream,
            closeTimeout: FileTransfer.closeTimeout
        ) { _, _ in }
        return try Data(contentsOf: destination)
    }
}
