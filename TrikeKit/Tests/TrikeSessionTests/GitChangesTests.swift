import Foundation
import Testing

@testable import TrikeClient
import TrikeProtocol
@testable import TrikeSession

@Suite struct GitStatusParseTests {
    private func data(_ records: [String]) -> Data {
        Data(records.map { $0 + "\0" }.joined().utf8)
    }

    @Test func recordsOfEveryKind() {
        let status = GitParse.status(
            porcelainV2Z: data([
                "# branch.oid 0123456789abcdef0123456789abcdef01234567",
                "# branch.head main",
                "# branch.upstream origin/main",
                "# branch.ab +2 -1",
                "1 MM N... 100644 100644 100644 1111111111111111111111111111111111111111 2222222222222222222222222222222222222222 src/a b.swift",
                "2 R. N... 100644 100644 100644 3333333333333333333333333333333333333333 3333333333333333333333333333333333333333 R100 new name.txt",
                "old name.txt",
                "? untracked file.txt",
                "u UU N... 100644 100644 100644 100644 4444444444444444444444444444444444444444 5555555555555555555555555555555555555555 6666666666666666666666666666666666666666 conflict.txt",
                "! ignored.log",
            ]))
        #expect(status.branch == "main")
        #expect(status.ahead == 2)
        #expect(status.behind == 1)
        #expect(
            status.entries == [
                GitStatusEntry(path: "src/a b.swift", kind: .staged, code: "M"),
                GitStatusEntry(path: "src/a b.swift", kind: .unstaged, code: "M"),
                GitStatusEntry(path: "new name.txt", originalPath: "old name.txt", kind: .staged, code: "R"),
                GitStatusEntry(path: "untracked file.txt", kind: .untracked, code: "?"),
                GitStatusEntry(path: "conflict.txt", kind: .conflicted, code: "U"),
            ])
    }

    @Test func detachedHeadWithoutUpstream() {
        let status = GitParse.status(
            porcelainV2Z: data([
                "# branch.oid 0123456789abcdef0123456789abcdef01234567",
                "# branch.head (detached)",
                "1 .D N... 100644 100644 000000 1111111111111111111111111111111111111111 1111111111111111111111111111111111111111 gone.txt",
            ]))
        #expect(status.branch == nil)
        #expect(status.ahead == 0)
        #expect(status.behind == 0)
        #expect(status.entries == [GitStatusEntry(path: "gone.txt", kind: .unstaged, code: "D")])
    }

    @Test func emptyOutput() {
        #expect(GitParse.status(porcelainV2Z: Data()) == GitStatus(branch: nil, ahead: 0, behind: 0, entries: []))
    }
}

@Suite struct GitDiffParseTests {
    /// `git diff --cached` from git 2.x (core.quotepath on, so the accented name is quoted).
    static let fixture = #"""
        diff --git a/bin.dat b/bin.dat
        index bdc955b..8835708 100644
        Binary files a/bin.dat and b/bin.dat differ
        diff --git "a/caf\303\251 x.txt" "b/caf\303\251 x.txt"
        index 587be6b..975fbec 100644
        --- "a/caf\303\251 x.txt"\#t
        +++ "b/caf\303\251 x.txt"\#t
        @@ -1 +1 @@
        -x
        +y
        diff --git a/gone.txt b/gone.txt
        deleted file mode 100644
        index 286c5f5..0000000
        --- a/gone.txt
        +++ /dev/null
        @@ -1 +0,0 @@
        -gone
        diff --git a/new.txt b/new.txt
        new file mode 100644
        index 0000000..92d5444
        --- /dev/null
        +++ b/new.txt
        @@ -0,0 +1 @@
        +fresh
        diff --git a/nonl.txt b/nonl.txt
        index a6a9baf..e32b0df 100644
        --- a/nonl.txt
        +++ b/nonl.txt
        @@ -1 +1 @@
        -end
        +end
        \ No newline at end of file
        diff --git a/old.txt b/renamed.txt
        similarity index 100%
        rename from old.txt
        rename to renamed.txt
        diff --git a/two.txt b/two.txt
        index 0ff3bbb..9bebd18 100644
        --- a/two.txt
        +++ b/two.txt
        @@ -1,5 +1,5 @@
         1
        -2
        +two
         3
         4
         5
        @@ -15,6 +15,6 @@
         15
         16
         17
        -18
        +eighteen
         19
         20

        """#

    private func file(_ name: String) -> FileDiff? {
        GitParse.diff(Self.fixture).first { $0.id == name }
    }

    @Test func filesInOrder() {
        #expect(
            GitParse.diff(Self.fixture).map(\.id) == [
                "bin.dat", "café x.txt", "gone.txt", "new.txt", "nonl.txt", "renamed.txt", "two.txt",
            ])
    }

    @Test func modifiedFileWithTwoHunks() throws {
        let diff = try #require(file("two.txt"))
        #expect(diff.oldPath == "two.txt")
        #expect(diff.newPath == "two.txt")
        #expect(diff.added == 2)
        #expect(diff.removed == 2)
        #expect(diff.hunks.map(\.header) == ["@@ -1,5 +1,5 @@", "@@ -15,6 +15,6 @@"])
        let first = diff.hunks[0].lines
        #expect(first.map(\.kind) == [.context, .removed, .added, .context, .context, .context])
        #expect(first.map(\.oldNumber) == [1, 2, nil, 3, 4, 5])
        #expect(first.map(\.newNumber) == [1, nil, 2, 3, 4, 5])
        #expect(first[2].text == "two")
        let second = diff.hunks[1].lines
        #expect(second.map(\.oldNumber) == [15, 16, 17, 18, nil, 19, 20])
        #expect(second.map(\.newNumber) == [15, 16, 17, nil, 18, 19, 20])
        #expect(second[4].text == "eighteen")
    }

    @Test func newAndDeletedFiles() throws {
        let new = try #require(file("new.txt"))
        #expect(new.oldPath == nil)
        #expect(new.newPath == "new.txt")
        #expect(new.added == 1)
        #expect(new.hunks[0].lines == [DiffLine(kind: .added, text: "fresh", oldNumber: nil, newNumber: 1)])
        let gone = try #require(file("gone.txt"))
        #expect(gone.oldPath == "gone.txt")
        #expect(gone.newPath == nil)
        #expect(gone.removed == 1)
        #expect(gone.hunks[0].lines == [DiffLine(kind: .removed, text: "gone", oldNumber: 1, newNumber: nil)])
    }

    @Test func renameWithoutHunks() throws {
        let diff = try #require(file("renamed.txt"))
        #expect(diff.oldPath == "old.txt")
        #expect(diff.newPath == "renamed.txt")
        #expect(diff.hunks.isEmpty)
        #expect(diff.added == 0 && diff.removed == 0)
    }

    @Test func binaryFile() throws {
        let diff = try #require(file("bin.dat"))
        #expect(diff.isBinary)
        #expect(diff.oldPath == "bin.dat" && diff.newPath == "bin.dat")
        #expect(diff.hunks.isEmpty)
    }

    @Test func noNewlineAtEnd() throws {
        let diff = try #require(file("nonl.txt"))
        #expect(diff.hunks[0].lines.map(\.kind) == [.removed, .added, .noNewline])
        #expect(diff.hunks[0].lines[2].text == "No newline at end of file")
        #expect(diff.hunks[0].lines[2].oldNumber == nil)
        #expect(diff.added == 1 && diff.removed == 1)
    }

    @Test func quotedPathWithSpace() throws {
        let diff = try #require(file("café x.txt"))
        #expect(diff.oldPath == "café x.txt")
        #expect(diff.newPath == "café x.txt")
        #expect(diff.hunks[0].lines.map(\.text) == ["x", "y"])
    }

    @Test func unquotedHeaderWithSpacesAndCarriageReturns() {
        let text = "diff --git a/x y.txt b/x y.txt\r\nnew file mode 100644\r\nindex 0000000..e69de29\r\n"
        let diffs = GitParse.diff(text)
        #expect(diffs.count == 1)
        #expect(diffs.first?.oldPath == nil)
        #expect(diffs.first?.newPath == "x y.txt")
    }

    @Test func removedLineThatLooksLikeAHeader() throws {
        let text = "diff --git a/a b/a\n--- a/a\n+++ b/a\n@@ -1,2 +1,1 @@\n--- not a header\n keep\n"
        let diff = try #require(GitParse.diff(text).first)
        #expect(diff.oldPath == "a")
        #expect(diff.hunks[0].lines.map(\.kind) == [.removed, .context])
        #expect(diff.hunks[0].lines[0].text == "-- not a header")
    }

    @Test func intralineMarksOnlyTheChangedWord() throws {
        let text = "diff --git a/s b/s\n--- a/s\n+++ b/s\n@@ -1 +1 @@\n-let x = 1\n+let x = 2\n"
        let lines = try #require(GitParse.diff(text).first).hunks[0].lines
        #expect(lines[0].changedRanges == [8..<9])
        #expect(lines[1].changedRanges == [8..<9])
    }

    @Test func intralinePairsRunsAndSkipsLongLines() {
        let long = String(repeating: "a", count: 501)
        var lines = [
            DiffLine(kind: .removed, text: "foo(bar)", oldNumber: 1, newNumber: nil),
            DiffLine(kind: .removed, text: long, oldNumber: 2, newNumber: nil),
            DiffLine(kind: .added, text: "foo(baz)", oldNumber: nil, newNumber: 1),
            DiffLine(kind: .added, text: long + "b", oldNumber: nil, newNumber: 2),
            DiffLine(kind: .added, text: "extra", oldNumber: nil, newNumber: 3),
        ]
        GitParse.markIntraline(&lines)
        #expect(lines.map(\.changedRanges) == [[4..<7], [], [4..<7], [], []])
    }

    @Test func intralineLeavesUnrelatedLinesUnmarked() {
        #expect(GitParse.changedRange("alpha", "omega") == nil)
        #expect(GitParse.changedRange("same", "same") == nil)
        // A pure insertion marks only the new line.
        #expect(GitParse.changedRange("a b", "a x b")! == (2..<2, 2..<4))
    }
}

@Suite struct GitLogParseTests {
    @Test func twoRecordsWithUnicode() {
        let text =
            "cc96a6d86f0000000000000000000000000000ab\u{1f}Trike Test\u{1f}1765605542\u{1f}second: ünïcode ✓\u{1e}\n"
            + "5fb6f56cc90000000000000000000000000000cd\u{1f}Ann\u{1f}1765605000\u{1f}first\u{1f}with a unit separator\u{1e}\n"
        let commits = GitParse.log(Data(text.utf8))
        #expect(commits.count == 2)
        #expect(commits[0].id == "cc96a6d86f0000000000000000000000000000ab")
        #expect(commits[0].author == "Trike Test")
        #expect(commits[0].date == Date(timeIntervalSince1970: 1_765_605_542))
        #expect(commits[0].subject == "second: ünïcode ✓")
        #expect(commits[1].subject == "first\u{1f}with a unit separator")
    }

    @Test func emptyLog() {
        #expect(GitParse.log(Data()).isEmpty)
    }
}

@Suite struct GitChangesLineTests {
    @Test func typedLineIsOneShortLine() {
        let id = "c932560b-7e92-438d-95a8-027ad001526a"
        for commands in [GitChanges.snapshotCommands, GitChanges.showCommands(String(repeating: "f", count: 64))] {
            let line = GitChanges.line(id: id, commands: commands)
            #expect(line.hasPrefix(" exec /bin/sh -c '"))
            #expect(line.hasSuffix("'\r"))
            #expect(!line.dropLast().contains("\r") && !line.contains("\n"))
            // One quoted argument: no single quote inside it.
            #expect(line.filter { $0 == "'" }.count == 2)
            // Under the 1024-byte line limit of a macOS tty in canonical mode.
            #expect(line.utf8.count < 1024)
        }
    }

    @Test func commitIDs() {
        #expect(GitChanges.isCommitID("cc96a6d"))
        #expect(GitChanges.isCommitID(String(repeating: "f", count: 64)))
        #expect(!GitChanges.isCommitID("cc96a6"))
        #expect(!GitChanges.isCommitID("CC96A6D"))
        #expect(!GitChanges.isCommitID("cc96a6d; rm -rf ~"))
        // A combining mark merges with the digit into one Character that still "is" a digit.
        #expect(!GitChanges.isCommitID("0\u{301}c96a6d"))
        #expect(!GitChanges.isCommitID("cc96a6d\u{301}'"))
    }

    @Test func promptDetection() {
        let atPrompt: JSONValue = [
            "last_exit": nil, "child": ["pid": 817, "name": "login"], "foreground": ["pid": 819, "name": "zsh"],
            "ancestors": [["pid": 817, "name": "login"]],
        ]
        #expect(GitChanges.isAtPrompt(atPrompt))
        let starting: JSONValue = ["last_exit": nil, "child": ["pid": 800, "name": "rex"]]
        #expect(!GitChanges.isAtPrompt(starting))
        let running: JSONValue = [
            "last_exit": nil, "child": ["pid": 817, "name": "login"], "foreground": ["pid": 900, "name": "brew"],
            "ancestors": [["pid": 819, "name": "zsh"], ["pid": 817, "name": "login"]],
        ]
        #expect(!GitChanges.isAtPrompt(running))
        let direct: JSONValue = ["last_exit": nil, "child": ["pid": 5, "name": "bash"], "foreground": ["pid": 5, "name": "bash"]]
        #expect(GitChanges.isAtPrompt(direct))
    }
}

@Suite struct GitParseEdgeTests {
    private func bytes(_ text: String) -> ArraySlice<UInt8> { Array(text.utf8)[...] }

    @Test func escapeDecoding() {
        let quoted = #""a\tb\"c\\d\101\303\251\n""#
        #expect(GitParse.decode(GitParse.unquote(bytes(quoted))) == "a\tb\"c\\dAé\n")
        #expect(GitParse.decode(GitParse.unquote(bytes("plain name"))) == "plain name")
    }

    @Test func linesStartingWithACombiningMark() throws {
        let text = "diff --git a/s b/s\n--- a/s\n+++ b/s\n@@ -1,2 +1,2 @@\n-a\n+\u{301}b\n c\n"
        let diff = try #require(GitParse.diff(text).first)
        #expect(diff.hunks.count == 1)
        #expect(diff.hunks[0].lines.map(\.kind) == [.removed, .added, .context])
        #expect(diff.hunks[0].lines[1].text == "\u{301}b")
        #expect(diff.hunks[0].lines[2].newNumber == 2)
    }

    @Test func pathsStartingWithACombiningMark() throws {
        let diff = try #require(
            GitParse.diff("diff --git a/\u{301}x b/\u{301}x\n--- a/\u{301}x\n+++ b/\u{301}x\n@@ -1 +1 @@\n-1\n+2\n").first)
        #expect(diff.oldPath == "\u{301}x")
        #expect(diff.newPath == "\u{301}x")
        let record =
            "1 .M N... 100644 100644 100644 1111111111111111111111111111111111111111 1111111111111111111111111111111111111111 \u{301}x\0? \u{301}y\0"
        let status = GitParse.status(porcelainV2Z: Data(record.utf8))
        #expect(
            status.entries == [
                GitStatusEntry(path: "\u{301}x", kind: .unstaged, code: "M"),
                GitStatusEntry(path: "\u{301}y", kind: .untracked, code: "?"),
            ])
        let log = GitParse.log(Data("abc\u{1f}\u{301}Ann\u{1f}1\u{1f}\u{301}subject\u{1e}\n".utf8))
        #expect(log.first?.author == "\u{301}Ann")
        #expect(log.first?.subject == "\u{301}subject")
    }

    @Test func combinedDiffsAreSkipped() {
        let text = """
            diff --cc both.txt
            index 1111111,2222222..3333333
            --- a/both.txt
            +++ b/both.txt
            @@@ -1,1 -1,1 +1,1 @@@
            - one
             -two
            ++three
            diff --git a/after.txt b/after.txt
            --- a/after.txt
            +++ b/after.txt
            @@ -1 +1 @@
            -x
            +y

            """
        let diffs = GitParse.diff(text)
        #expect(diffs.map(\.id) == ["after.txt"])
        #expect(diffs.first?.added == 1)
    }

    @Test func renameWithSpacesUnquoted() throws {
        let text = "diff --git a/old name.txt b/new name.txt\nsimilarity index 100%\nrename from old name.txt\nrename to new name.txt\n"
        let diff = try #require(GitParse.diff(text).first)
        #expect(diff.oldPath == "old name.txt")
        #expect(diff.newPath == "new name.txt")
        #expect(diff.hunks.isEmpty)
    }

    @Test func headerOnlyPathsWithSpaces() {
        #expect(GitParse.headerPaths(bytes("a/x y b/x y")) == ("x y", "x y"))
        #expect(GitParse.headerPaths(bytes("a/one b/two")) == ("one", "two"))
        #expect(GitParse.headerPaths(bytes(#"a/plain "b/caf\303\251""#)) == ("plain", "café"))
    }

    @Test func crlfDiffFromData() throws {
        let diff = try #require(GitParse.diff(Data("diff --git a/w b/w\r\n--- a/w\r\n+++ b/w\r\n@@ -1 +1 @@\r\n-a\r\n+b\r\n".utf8)).first)
        #expect(diff.hunks[0].lines.map(\.text) == ["a", "b"])
    }
}

// MARK: - The run, against fakes

/// A control connection that records every request and answers from a script.
fileprivate actor ScriptedControl: ControlTransport {
    typealias Responder = @Sendable (_ method: String, _ payload: JSONValue, _ seen: [String]) async throws -> JSONValue
    private(set) var requests: [(method: String, payload: JSONValue)] = []
    private let responder: Responder

    init(_ responder: @escaping Responder) { self.responder = responder }

    func request(_ method: String, _ payload: JSONValue) async throws -> JSONValue {
        requests.append((method, payload))
        return try await responder(method, payload, requests.map(\.method))
    }

    var isClosed: Bool { false }
    func close() {}

    /// The blocks `block.close` was sent for.
    var closed: [String] { requests.filter { $0.method == "block.close" }.compactMap { $0.payload["block_id"]?.stringValue } }
    var methods: [String] { requests.map(\.method) }
}

/// A bytes stream that serves the file named by its ticket in one message.
fileprivate final class ServedStream: BytesStream, @unchecked Sendable {
    private let files: [String: Data]
    private let lock = NSLock()
    private var pending: Data?

    init(_ files: [String: Data]) { self.files = files }

    func open(ticket: String) async throws { lock.withLock { pending = files[ticket] ?? Data() } }
    func send(_ data: Data) async throws {}
    func finish() async throws {}
    func receive() async throws -> Data? {
        lock.withLock {
            defer { pending = nil }
            return pending?.isEmpty == false ? pending : nil
        }
    }
    func waitForClose(timeout: Duration) async -> Int { 1000 }
    func closeCode() async -> Int? { 1000 }
    func cancel() {}
}

@Suite struct GitChangesRunTests {
    static let session = "session:s"
    static let source = "block:source"
    static let created = "block:new"
    static let fast = GitChanges.Timing(
        readyPoll: .milliseconds(5), readyLimit: .milliseconds(100), donePoll: .milliseconds(5),
        doneLimit: .seconds(2), liveCheckEvery: 1000, overall: .seconds(5), cleanupWait: .seconds(1))

    static let atPrompt: JSONValue = [
        "last_exit": nil, "child": ["pid": 1, "name": "login"], "foreground": ["pid": 2, "name": "zsh"],
        "ancestors": [["pid": 1, "name": "login"]],
    ]

    /// Answers like Rex: `results` are the names in the result directory (nil: not there yet),
    /// `files` their contents.
    fileprivate static func control(
        cwdStatus: String = "ok", results: [String]?, files: [String: Data] = [:],
        newBlockDelay: Duration = .zero, goneAfterWrite: Bool = false
    ) -> ScriptedControl {
        ScriptedControl { method, payload, seen in
            let path = payload["args"]?["path"]?.stringValue ?? ""
            switch method {
            case "session.list_blocks":
                return [
                    "blocks": [
                        // Left over: closed by the sweep.
                        [
                            "block_id": "block:orphan", "flavor": .string(GitChanges.shellFlavor), "label": "trike-changes",
                            "placement": "detached",
                        ],
                        // Another run's, owned: left alone.
                        [
                            "block_id": "block:owned", "flavor": .string(GitChanges.shellFlavor), "label": "trike-changes",
                            "placement": "detached", "owner": "client:other",
                        ],
                        // The user's own shells: never touched.
                        [
                            "block_id": "block:user", "flavor": .string(GitChanges.shellFlavor), "label": "trike-changes",
                            "placement": "placed",
                        ],
                    ]
                ]
            case "session.new_block":
                try? await Task.sleep(for: newBlockDelay)
                return ["block_id": .string(created), "revision": 1]
            case GitChanges.processMethod:
                if goneAfterWrite, seen.contains(GitChanges.writeMethod) {
                    throw RexError(method: method, error: ["code": "not_found"])
                }
                return atPrompt
            case GitChanges.writeMethod, "block.close":
                return [:]
            case FileTransfer.listDir where path.hasPrefix("/tmp/trike-changes/"):
                guard let results else { return ["path": .string(path), "status": "missing", "entries": []] }
                return [
                    "path": .string(path), "status": "ok",
                    "entries": .array(results.map { ["name": .string($0), "file": true] }),
                ]
            case FileTransfer.listDir:
                return ["path": .string(path), "status": .string(cwdStatus), "entries": []]
            case FileTransfer.downloadBegin:
                let name = (path as NSString).lastPathComponent
                return ["ticket": .string(name), "size": .int(files[name]?.count ?? 0), "name": .string(name)]
            default:
                throw RexError(method: method, error: ["code": "unknown_method"])
            }
        }
    }

    fileprivate static func snapshot(_ control: ScriptedControl, files: [String: Data] = [:], timing: GitChanges.Timing = fast)
        async throws -> ChangesSnapshot
    {
        try await GitChanges.snapshot(
            cwd: "/repo", sessionID: session, sourceBlockID: source, control: control,
            endpoint: try ServerEndpoint("ws://127.0.0.1:1"), timing: timing, makeStream: { _ in ServedStream(files) })
    }

    @Test func snapshotDownloadsParsesAndCloses() async throws {
        let files: [String: Data] = [
            "root": Data("/repo\n".utf8),
            "status": Data("# branch.head main\0? new.txt\0".utf8),
            "unstaged": Data("diff --git a/a b/a\n--- a/a\n+++ b/a\n@@ -1 +1 @@\n-x\n+y\n".utf8),
            "staged": Data(),
            "log": Data("abc\u{1f}Ann\u{1f}1\u{1f}first\u{1e}\n".utf8),
        ]
        let control = Self.control(results: ["root", "status", "unstaged", "staged", "log", "done"], files: files)
        let snapshot = try await Self.snapshot(control, files: files)
        #expect(snapshot.root == "/repo")
        #expect(snapshot.status.branch == "main")
        #expect(snapshot.unstaged.first?.added == 1)
        #expect(snapshot.staged.isEmpty)
        #expect(snapshot.commits.map(\.subject) == ["first"])
        #expect(await control.closed == ["block:orphan", Self.created])
        let write = await control.requests.first { $0.method == GitChanges.writeMethod }
        #expect(write?.payload["block_id"]?.stringValue == Self.created)
    }

    @Test func notARepositoryClosesTheBlock() async throws {
        let files = ["error": Data("norepo\n".utf8)]
        let control = Self.control(results: ["error", "done"], files: files)
        await #expect(throws: ChangesError.notARepository) { try await Self.snapshot(control, files: files) }
        #expect(await control.closed.last == Self.created)
    }

    @Test func unknownErrorWordsAreNotEchoed() async throws {
        let files = ["error": Data("something private\n".utf8)]
        let control = Self.control(results: ["error", "done"], files: files)
        await #expect(throws: ChangesError.failed(GitChanges.Reason.unexpected)) {
            try await Self.snapshot(control, files: files)
        }
    }

    @Test func missingDirectoryStartsNoShell() async throws {
        let control = Self.control(cwdStatus: "missing", results: nil)
        await #expect(throws: ChangesError.directoryMissing) { try await Self.snapshot(control) }
        #expect(await !control.methods.contains("session.new_block"))
    }

    @Test func timeoutClosesTheBlock() async throws {
        var timing = Self.fast
        timing.doneLimit = .milliseconds(100)
        let control = Self.control(results: nil)
        await #expect(throws: ChangesError.timedOut) { try await Self.snapshot(control, timing: timing) }
        #expect(await control.closed.last == Self.created)
    }

    @Test func overallDeadlineReturnsAtOnceAndClosesInTheBackground() async throws {
        var timing = Self.fast
        timing.overall = .milliseconds(150)
        let control = Self.control(results: nil)
        let start = ContinuousClock.now
        await #expect(throws: ChangesError.timedOut) { try await Self.snapshot(control, timing: timing) }
        #expect(ContinuousClock.now - start < .seconds(1))
        #expect(await eventually { await control.closed.last == Self.created })
    }

    @Test func shellThatEndsWithoutResultsFailsEarly() async throws {
        var timing = Self.fast
        timing.liveCheckEvery = 2
        timing.doneLimit = .seconds(10)
        let control = Self.control(results: nil, goneAfterWrite: true)
        await #expect(throws: ChangesError.failed(GitChanges.Reason.shellEnded)) {
            try await Self.snapshot(control, timing: timing)
        }
    }

    @Test func cancelWhileTheBlockIsBeingMadeStillClosesIt() async throws {
        let control = Self.control(results: nil, newBlockDelay: .milliseconds(300))
        let task = Task { try await Self.snapshot(control) }
        #expect(await eventually { await control.methods.contains("session.new_block") })
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await eventually { await control.closed.last == Self.created })
        #expect(await !control.methods.contains(GitChanges.writeMethod))
    }

    @Test func showReportsTheCap() async throws {
        let diff = "diff --git a/a b/a\n--- a/a\n+++ b/a\n@@ -1 +1 @@\n-x\n+y\n"
        for (size, truncated) in [(diff.utf8.count, false), (GitChanges.diffCap, true)] {
            // The diff, then filler up to `size` on one line after it (outside any hunk).
            var data = Data(diff.utf8)
            data.append(Data(repeating: UInt8(ascii: "x"), count: size - data.count))
            let files = ["show": data]
            let control = Self.control(results: ["show", "done"], files: files)
            let changes = try await GitChanges.show(
                commit: "c96a6d0", cwd: "/repo", sessionID: Self.session, sourceBlockID: Self.source, control: control,
                endpoint: try ServerEndpoint("ws://127.0.0.1:1"), timing: Self.fast,
                makeStream: { _ in ServedStream(files) })
            #expect(changes.files.map(\.id) == ["a"])
            #expect(changes.truncated == truncated)
            #expect(await control.closed.last == Self.created)
        }
    }

    @Test func invalidCommitIsRefusedBeforeAnyRequest() async throws {
        let control = Self.control(results: nil)
        await #expect(throws: ChangesError.failed(GitChanges.Reason.invalidCommit)) {
            _ = try await GitChanges.show(
                commit: "0\u{301}c96a6d", cwd: "/repo", sessionID: Self.session, sourceBlockID: Self.source,
                control: control, endpoint: try ServerEndpoint("ws://127.0.0.1:1"))
        }
        #expect(await control.methods.isEmpty)
    }
}
