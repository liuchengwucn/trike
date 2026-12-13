import ArgumentParser
import Foundation
import TrikeClient
import TrikeProtocol
import TrikeSession

/// Shows a terminal's git changes the way the app fetches them: git runs in a detached shell
/// block, and the results come back through the terminal's block (`GitChanges`).
struct Changes: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Show the git status, diffs and recent commits of a terminal's directory.")

    @OptionGroup var server: ServerOptions
    @Option(help: "The session ID (session:<uuid>)") var session: String
    @Option(help: "The terminal's block ID (block:<uuid>)") var block: String
    @Option(help: "Show this commit's diff instead") var commit: String?
    @Option(help: "Use this directory instead of the terminal's working directory") var cwd: String?
    @Flag(help: "Print TrikeKit's log lines on stderr") var verbose = false

    func run() async throws {
        if verbose {
            TrikeLog.sink = StderrLog()
            TrikeLog.recording = true
        }
        let endpoint = try server.serverEndpoint()
        let control = try await ControlClient.connect(to: endpoint, name: "trike-cli changes")
        do {
            try await show(control: control, endpoint: endpoint)
        } catch {
            await control.close()
            if error is ExitCode { throw error }
            print("failed: \(error)")
            throw ExitCode(1)
        }
        await control.close()
    }

    private func show(control: ControlClient, endpoint: ServerEndpoint) async throws {
        _ = try await control.call("session.attach", ["session_id": .string(session)])
        let directory: String
        if let cwd {
            directory = cwd
        } else {
            let result = try await control.blockRequest(
                sessionID: session, blockID: block, method: FileTransfer.pwd, args: [:])
            guard let path = FileTransfer.pwdPath(result) else {
                print("failed: the terminal reports no working directory")
                throw ExitCode(1)
            }
            directory = path
        }
        let start = ContinuousClock.now
        if let commit {
            let changes = try await GitChanges.show(
                commit: commit, cwd: directory, sessionID: session, sourceBlockID: block, control: control,
                endpoint: endpoint)
            eprint("took \(ContinuousClock.now - start)")
            print("commit \(commit): \(changes.files.count) file(s)\(changes.truncated ? " (cut at 5 MB)" : "")")
            printDiffs(changes.files)
            return
        }
        let snapshot = try await GitChanges.snapshot(
            cwd: directory, sessionID: session, sourceBlockID: block, control: control, endpoint: endpoint)
        eprint("took \(ContinuousClock.now - start)")
        let status = snapshot.status
        print("root \(snapshot.root ?? "-")")
        print("branch \(status.branch ?? "(detached)")  ahead \(status.ahead)  behind \(status.behind)")
        for (title, kind) in [
            ("staged", GitStatusEntry.Kind.staged), ("unstaged", .unstaged), ("untracked", .untracked),
            ("conflicted", .conflicted),
        ] {
            let entries = status.entries.filter { $0.kind == kind }
            guard !entries.isEmpty else { continue }
            print("\(title):")
            for entry in entries {
                let original = entry.originalPath.map { " (from \($0))" } ?? ""
                print("    \(entry.code) \(entry.path)\(original)")
            }
        }
        print("staged diff:")
        printDiffs(snapshot.staged)
        print("unstaged diff:")
        printDiffs(snapshot.unstaged)
        if snapshot.truncated { print("(a diff was cut at \(GitChanges.diffCap) bytes)") }
        print("commits:")
        for commit in snapshot.commits {
            print("    \(commit.id.prefix(10))  \(commit.date.ISO8601Format())  \(commit.author): \(commit.subject)")
        }
    }

    private func printDiffs(_ diffs: [FileDiff]) {
        for diff in diffs {
            let name =
                diff.oldPath != nil && diff.newPath != nil && diff.oldPath != diff.newPath
                ? "\(diff.oldPath!) -> \(diff.newPath!)" : (diff.newPath ?? diff.oldPath ?? "?")
            print("    \(name)  +\(diff.added) -\(diff.removed)\(diff.isBinary ? "  (binary)" : "")")
            guard let hunk = diff.hunks.first else { continue }
            print("      \(hunk.header)")
            for line in hunk.lines {
                let marker =
                    switch line.kind {
                    case .context: " "
                    case .added: "+"
                    case .removed: "-"
                    case .noNewline: "\\"
                    }
                let changed = line.changedRanges.isEmpty ? "" : "   changed \(line.changedRanges)"
                print("      \(marker)\(line.text)\(changed)")
            }
        }
    }
}
