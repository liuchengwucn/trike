import Foundation
import Testing

@testable import TrikeSession

// MARK: PathTap.candidate

/// The candidate at the first character of `needle` in `line`, plus `offset`.
private func tap(_ line: String, at needle: String, offset: Int = 0) -> PathCandidate? {
    guard let range = line.range(of: needle) else {
        Issue.record("no \(needle) in \(line)")
        return nil
    }
    return PathTap.candidate(in: line, at: line.distance(from: line.startIndex, to: range.lowerBound) + offset)
}

@Test func takesThePathInsideAnAgentsToolCall() {
    let line = "⏺ Update(App/Trike/Home/SessionHeader.swift)"
    #expect(tap(line, at: "Home") == PathCandidate(path: "App/Trike/Home/SessionHeader.swift"))
    #expect(tap(line, at: "App") == PathCandidate(path: "App/Trike/Home/SessionHeader.swift"))
    #expect(tap(line, at: ".swift", offset: 5) == PathCandidate(path: "App/Trike/Home/SessionHeader.swift"))
    // The tool's name is not a path; nor is the bracket.
    #expect(tap(line, at: "Update") == nil)
    #expect(tap(line, at: "(") == nil)
}

@Test func splitsOffALineAndColumn() {
    #expect(tap("error at src/main.rs:42:7", at: "main") == PathCandidate(path: "src/main.rs", line: 42, column: 7))
    #expect(tap("src/main.rs:42: unused", at: "src") == PathCandidate(path: "src/main.rs", line: 42))
    #expect(tap("see (docs/design.md:12)", at: "design") == PathCandidate(path: "docs/design.md", line: 12))
}

@Test func takesDotSlashAndHomePaths() {
    #expect(tap("run ./build.sh now", at: "build") == PathCandidate(path: "./build.sh"))
    #expect(tap("~/notes/todo.md", at: "todo") == PathCandidate(path: "~/notes/todo.md"))
    #expect(tap("cat /etc/hosts", at: "hosts") == PathCandidate(path: "/etc/hosts"))
}

@Test func cutsQuotesAndTrailingPunctuation() {
    #expect(tap(#"  "quoted/path.txt","#, at: "path") == PathCandidate(path: "quoted/path.txt"))
    #expect(tap("Wrote `lib/a.ts`.", at: "lib") == PathCandidate(path: "lib/a.ts"))
    #expect(tap("Edited README.md.", at: "READ") == PathCandidate(path: "README.md"))
    #expect(tap("files: a/b.c, d/e.f", at: "a/b") == PathCandidate(path: "a/b.c"))
}

@Test func takesABareFileName() {
    #expect(tap("README.md", at: "README") == PathCandidate(path: "README.md"))
    #expect(tap("modified:   Package.swift", at: "Package") == PathCandidate(path: "Package.swift"))
}

@Test func refusesWhatIsNotAPath() {
    #expect(tap("release v1.2.3 is out", at: "v1") == nil)
    #expect(tap("version 1.2.3", at: "1.2") == nil)
    #expect(tap("took 3.14 seconds", at: "3.14") == nil)
    #expect(tap("open https://x.y/z now", at: "x.y") == nil)
    #expect(tap("a / b", at: "/") == nil)
    #expect(tap("just words here", at: "words") == nil)
    // A space.
    #expect(tap("cat README.md", at: " ") == nil)
    #expect(PathTap.candidate(in: "README.md", at: 9) == nil)
    #expect(PathTap.candidate(in: "README.md", at: -1) == nil)
    #expect(PathTap.candidate(in: String(repeating: "a/", count: 600), at: 3) == nil)
}

@Test func takesAPathAmongChineseText() {
    #expect(tap("文件 docs/设计.md 里", at: "设计") == PathCandidate(path: "docs/设计.md"))
    #expect(tap("见：docs/设计.md（第 3 行）", at: "docs") == PathCandidate(path: "docs/设计.md"))
}

// MARK: file:// links and detected paths

@Test func readsAFileURL() {
    #expect(PathTap.path(fromFileURL: "file:///Users/a/b%20c.txt") == "/Users/a/b c.txt")
    #expect(PathTap.path(fromFileURL: "file://mac.local/p%20q") == "/p q")
    #expect(PathTap.path(fromFileURL: "FILE:///tmp/x#L3") == "/tmp/x")
    #expect(PathTap.path(fromFileURL: "https://x.y/z") == nil)
    #expect(PathTap.path(fromFileURL: "file://host") == nil)
    #expect(PathTap.path(fromFileURL: "file:///") == nil)
}

@Test func readsAPathGhosttyDetected() {
    #expect(PathTap.candidate(fromDetectedPath: "/Users/a/x.swift:10:2") == PathCandidate(
        path: "/Users/a/x.swift", line: 10, column: 2))
    #expect(PathTap.candidate(fromDetectedPath: "~/notes/todo.md") == PathCandidate(path: "~/notes/todo.md"))
    #expect(PathTap.candidate(fromDetectedPath: "https://x.y") == nil)
    #expect(PathTap.candidate(fromDetectedPath: "/") == nil)
}

// MARK: cells to characters

@Test func mapsCellsToCharactersCountingWideOnesTwice() {
    // 文 件 take cells 0–1 and 2–3, the space 4, "d" 5.
    let row = "文件 docs/设计.md"
    #expect(PathTap.characterIndex(in: row, cell: 0) == 0)
    #expect(PathTap.characterIndex(in: row, cell: 1) == 0)
    #expect(PathTap.characterIndex(in: row, cell: 3) == 1)
    #expect(PathTap.characterIndex(in: row, cell: 4) == 2)
    #expect(PathTap.characterIndex(in: row, cell: 5) == 3)
    // 设 is character 8 at cells 10–11.
    #expect(PathTap.characterIndex(in: row, cell: 11) == 8)
    #expect(PathTap.characterIndex(in: row, cell: 99) == nil)
    #expect(PathTap.characterIndex(in: "a👍b", cell: 3) == 2)
    #expect(PathTap.characterIndex(in: "abc", cell: -1) == nil)
}

// MARK: verify

@Test func verifiesAFolderAFileAndNothingElse() async {
    @Sendable func listing(_ status: String, _ path: String = "/Users/a/repo/docs") -> DirListing {
        DirListing(path: path, home: "/Users/a", status: status, entries: [], truncated: false)
    }
    #expect(await PathTap.verify("docs", within: .seconds(1)) { _ in listing("ok") } == .directory("/Users/a/repo/docs"))
    #expect(await PathTap.verify("docs/a.md", within: .seconds(1)) { _ in listing("not_dir", "/r/docs/a.md") }
        == .file("/r/docs/a.md"))
    #expect(await PathTap.verify("x", within: .seconds(1)) { _ in listing("missing") } == nil)
    #expect(await PathTap.verify("x", within: .seconds(1)) { _ in listing("denied") } == nil)
    #expect(await PathTap.verify("x", within: .seconds(1)) { _ in throw CancellationError() } == nil)
}

@Test func givesUpOnASlowMac() async {
    let clock = ContinuousClock()
    let start = clock.now
    let result = await PathTap.verify("docs", within: .milliseconds(100)) { _ in
        try await Task.sleep(for: .seconds(5))
        return DirListing(path: "/d", home: "", status: "ok", entries: [], truncated: false)
    }
    #expect(result == nil)
    #expect(clock.now - start < .seconds(2))
}

// MARK: grep output, options, file: tokens, limits

@Test func cutsGrepAndCompilerOutputAfterTheLine() {
    #expect(tap("src/x.swift:12:import Foo", at: "x.swift") == PathCandidate(path: "src/x.swift", line: 12))
    #expect(tap("src/main.rs:42:7:fn main()", at: "main.rs") == PathCandidate(
        path: "src/main.rs", line: 42, column: 7))
    // The tap on the matched text still names the file.
    #expect(tap("src/x.swift:12:import Foo", at: "import") == PathCandidate(path: "src/x.swift", line: 12))
    #expect(tap("lib/a.ts:3:", at: "lib") == PathCandidate(path: "lib/a.ts", line: 3))
    // Not a line: digits run on into letters.
    #expect(tap("a/b:12abc", at: "a/b") == PathCandidate(path: "a/b:12abc"))
}

@Test func takesAnOptionsValue() {
    #expect(tap("cc --out=build/x.txt", at: "build") == PathCandidate(path: "build/x.txt"))
    #expect(tap("ls -la docs/", at: "docs") == PathCandidate(path: "docs/"))
}

@Test func readsAFileURLTypedAsText() {
    #expect(tap("open file:///Users/a/b%20c.txt now", at: "Users") == PathCandidate(path: "/Users/a/b c.txt"))
    #expect(tap("file:/x", at: "x") == PathCandidate(path: "/x"))
    #expect(tap("file://host", at: "host") == nil)
}

@Test func takesATokenUpToTheLengthLimit() {
    let longest = String(repeating: "a/", count: 511) + "bc"
    #expect(longest.count == 1024)
    #expect(PathTap.candidate(in: longest, at: 0) == PathCandidate(path: longest))
    #expect(PathTap.candidate(in: longest + "d", at: 0) == nil)
    #expect(PathTap.candidate(in: "x " + longest + "d", at: 0) == nil)
}

@Test func readsADetectedPathWithTrailingPunctuation() {
    #expect(PathTap.candidate(fromDetectedPath: "/Users/a/x.swift.") == PathCandidate(path: "/Users/a/x.swift"))
    #expect(PathTap.candidate(fromDetectedPath: "/tmp/a.txt:3,") == PathCandidate(path: "/tmp/a.txt", line: 3))
}

@Test func sizesCombiningAndJoinedCharacters() {
    // e + U+0301: one narrow character.
    #expect(PathTap.cellWidth(of: "e\u{301}") == 1)
    #expect(PathTap.characterIndex(in: "e\u{301}/x", cell: 1) == 1)
    // A ZWJ family: one wide character.
    #expect(PathTap.cellWidth(of: "👨‍👩‍👧") == 2)
    #expect(PathTap.characterIndex(in: "👨‍👩‍👧a", cell: 2) == 1)
    // ❤ is narrow as text, wide with VS16.
    #expect(PathTap.cellWidth(of: "\u{2764}") == 1)
    #expect(PathTap.cellWidth(of: "\u{2764}\u{FE0F}") == 2)
    #expect(PathTap.cellWidth(of: "中") == 2)
}

@Test func refusesAListingWithoutAnAbsolutePath() async {
    let relative = DirListing(path: "docs", home: "", status: "ok", entries: [], truncated: false)
    #expect(await PathTap.verify("docs", within: .seconds(1)) { _ in relative } == nil)
}
