import Foundation

// MARK: - Model

/// `git status --porcelain=v2 -z --branch`, parsed.
public struct GitStatus: Sendable, Equatable {
    /// `# branch.head`; nil when the head is detached.
    public var branch: String?
    /// `# branch.ab +A -B`; 0 when absent (no upstream).
    public var ahead: Int
    public var behind: Int
    public var entries: [GitStatusEntry]

    public init(branch: String?, ahead: Int, behind: Int, entries: [GitStatusEntry]) {
        self.branch = branch
        self.ahead = ahead
        self.behind = behind
        self.entries = entries
    }
}

/// One file in one group. A file staged and changed again in the work tree is two entries.
public struct GitStatusEntry: Sendable, Equatable, Hashable {
    public enum Kind: Sendable { case staged, unstaged, untracked, conflicted }
    public var path: String
    /// The path before a rename or copy ("2" records).
    public var originalPath: String?
    public var kind: Kind
    /// The X (staged) or Y (unstaged) letter: M A D R C T; "?" for untracked, "U" for conflicted.
    public var code: Character

    public init(path: String, originalPath: String? = nil, kind: Kind, code: Character) {
        self.path = path
        self.originalPath = originalPath
        self.kind = kind
        self.code = code
    }
}

public struct GitCommit: Sendable, Equatable, Identifiable {
    /// The full hash.
    public var id: String
    public var author: String
    public var date: Date
    public var subject: String

    public init(id: String, author: String, date: Date, subject: String) {
        self.id = id
        self.author = author
        self.date = date
        self.subject = subject
    }
}

/// One file of a unified git diff.
public struct FileDiff: Sendable, Equatable, Identifiable {
    public var id: String { newPath ?? oldPath ?? "" }
    /// nil for /dev/null (a new file has no old path, a deleted file no new path).
    public var oldPath: String?
    public var newPath: String?
    public var isBinary: Bool
    public var hunks: [DiffHunk]
    public var added: Int
    public var removed: Int

    public init(oldPath: String?, newPath: String?, isBinary: Bool, hunks: [DiffHunk], added: Int, removed: Int) {
        self.oldPath = oldPath
        self.newPath = newPath
        self.isBinary = isBinary
        self.hunks = hunks
        self.added = added
        self.removed = removed
    }
}

public struct DiffHunk: Sendable, Equatable {
    /// The full "@@ -a,b +c,d @@ context" line.
    public var header: String
    public var lines: [DiffLine]

    public init(header: String, lines: [DiffLine]) {
        self.header = header
        self.lines = lines
    }
}

public struct DiffLine: Sendable, Equatable {
    public enum Kind: Sendable { case context, added, removed, noNewline }
    public var kind: Kind
    /// The line without its leading marker (and without a trailing "\r").
    public var text: String
    public var oldNumber: Int?
    public var newNumber: Int?
    /// Character (grapheme) offsets in `text` that differ from the paired line (intraline).
    public var changedRanges: [Range<Int>]

    public init(kind: Kind, text: String, oldNumber: Int?, newNumber: Int?, changedRanges: [Range<Int>] = []) {
        self.kind = kind
        self.text = text
        self.oldNumber = oldNumber
        self.newNumber = newNumber
        self.changedRanges = changedRanges
    }
}

// MARK: - Parsers

/// Parsers for git's output. They split and look at markers on bytes, never on Characters: a
/// combining mark after a separator or a marker would merge with it into one Character
/// ("+\u{301}x" does not start with "+" as a String). Only the parts kept are decoded.
public enum GitParse {
    typealias Bytes = ArraySlice<UInt8>

    static func decode(_ bytes: some Collection<UInt8>) -> String { String(decoding: bytes, as: UTF8.self) }

    // MARK: status

    /// `git status --porcelain=v2 -z --branch`: NUL-separated records. A "2" record's original
    /// path is the next record. Ignored files ("!") are left out.
    public static func status(porcelainV2Z data: Data) -> GitStatus {
        let records = [UInt8](data).split(separator: 0, omittingEmptySubsequences: false)
        var status = GitStatus(branch: nil, ahead: 0, behind: 0, entries: [])
        var index = 0
        while index < records.count {
            let record = records[index]
            index += 1
            guard let type = record.first else { continue }
            switch type {
            case UInt8(ascii: "#"):
                let fields = record.split(separator: 0x20, maxSplits: 2, omittingEmptySubsequences: false)
                guard fields.count == 3 else { continue }
                switch decode(fields[1]) {
                case "branch.head":
                    let head = decode(fields[2])
                    status.branch = head == "(detached)" ? nil : head
                case "branch.ab":
                    let counts = fields[2].split(separator: 0x20)
                    if counts.count >= 1 { status.ahead = Int(decode(counts[0].dropFirst())) ?? 0 }
                    if counts.count >= 2 { status.behind = Int(decode(counts[1].dropFirst())) ?? 0 }
                default:
                    break
                }
            case UInt8(ascii: "1"), UInt8(ascii: "2"):
                // 1 XY sub mH mI mW hH hI path / 2 XY sub mH mI mW hH hI Xscore path
                let count = type == UInt8(ascii: "1") ? 9 : 10
                let fields = record.split(separator: 0x20, maxSplits: count - 1, omittingEmptySubsequences: false)
                guard fields.count == count, fields[1].count == 2 else { continue }
                let path = decode(fields[count - 1])
                var original: String?
                if type == UInt8(ascii: "2"), index < records.count {
                    original = decode(records[index])
                    index += 1
                }
                let x = fields[1].first!, y = fields[1].last!
                if x != UInt8(ascii: ".") {
                    status.entries.append(
                        GitStatusEntry(path: path, originalPath: original, kind: .staged, code: Character(Unicode.Scalar(x))))
                }
                if y != UInt8(ascii: ".") {
                    status.entries.append(
                        GitStatusEntry(path: path, originalPath: original, kind: .unstaged, code: Character(Unicode.Scalar(y))))
                }
            case UInt8(ascii: "u"):
                // u XY sub m1 m2 m3 mW h1 h2 h3 path
                let fields = record.split(separator: 0x20, maxSplits: 10, omittingEmptySubsequences: false)
                guard fields.count == 11 else { continue }
                status.entries.append(GitStatusEntry(path: decode(fields[10]), kind: .conflicted, code: "U"))
            case UInt8(ascii: "?"):
                guard record.count > 2 else { continue }
                status.entries.append(GitStatusEntry(path: decode(record.dropFirst(2)), kind: .untracked, code: "?"))
            default:
                break  // "!" (ignored) and anything unknown
            }
        }
        return status
    }

    // MARK: log

    /// `git log --format=%H%x1f%an%x1f%at%x1f%s%x1e`: records end with 0x1e, fields split by 0x1f.
    public static func log(_ data: Data) -> [GitCommit] {
        var commits: [GitCommit] = []
        for record in [UInt8](data).split(separator: 0x1e) {
            let trimmed = record.drop { $0 == 0x0a || $0 == 0x0d }
            let fields = trimmed.split(separator: 0x1f, maxSplits: 3, omittingEmptySubsequences: false)
            guard fields.count == 4, !fields[0].isEmpty, let seconds = TimeInterval(decode(fields[2])) else { continue }
            commits.append(
                GitCommit(
                    id: decode(fields[0]), author: decode(fields[1]), date: Date(timeIntervalSince1970: seconds),
                    subject: decode(fields[3])))
        }
        return commits
    }

    // MARK: diff

    /// A unified diff as `git diff` / `git show --format=` writes it (possibly cut short).
    /// Combined diffs of merges (`diff --cc`, `diff --combined`) are skipped.
    public static func diff(_ data: Data) -> [FileDiff] {
        let bytes = [UInt8](data)
        var parser = DiffParser()
        var start = 0
        while start < bytes.count {
            let end = bytes[start...].firstIndex(of: 0x0a) ?? bytes.count
            var lineEnd = end
            if lineEnd > start, bytes[lineEnd - 1] == 0x0d { lineEnd -= 1 }
            parser.feed(bytes[start..<lineEnd])
            start = end + 1
        }
        return parser.finish()
    }

    public static func diff(_ text: String) -> [FileDiff] { diff(Data(text.utf8)) }

    private enum Marker {
        static let diffGit = Array("diff --git ".utf8)
        static let diffCC = Array("diff --cc ".utf8)
        static let diffCombined = Array("diff --combined ".utf8)
        static let hunk = Array("@@ ".utf8)
        static let old = Array("--- ".utf8)
        static let new = Array("+++ ".utf8)
        static let newFile = Array("new file mode".utf8)
        static let deletedFile = Array("deleted file mode".utf8)
        static let renameFrom = Array("rename from ".utf8)
        static let renameTo = Array("rename to ".utf8)
        static let copyFrom = Array("copy from ".utf8)
        static let copyTo = Array("copy to ".utf8)
        static let binaryFiles = Array("Binary files ".utf8)
        static let binaryPatch = Array("GIT binary patch".utf8)
        static let devNull = Array("/dev/null".utf8)
        static let a = Array("a/".utf8)
        static let b = Array("b/".utf8)
    }

    private struct DiffParser {
        var files: [FileDiff] = []
        var file: FileDiff?
        var hunk: DiffHunk?
        /// Inside a combined diff: everything up to the next "diff --git" is left out.
        var skipping = false
        var oldLine = 0, newLine = 0
        var oldLeft = 0, newLeft = 0

        mutating func feed(_ line: Bytes) {
            if line.starts(with: Marker.diffGit) {
                closeFile()
                skipping = false
                let (old, new) = GitParse.headerPaths(line.dropFirst(Marker.diffGit.count))
                file = FileDiff(oldPath: old, newPath: new, isBinary: false, hunks: [], added: 0, removed: 0)
                return
            }
            if line.starts(with: Marker.diffCC) || line.starts(with: Marker.diffCombined) {
                closeFile()
                skipping = true
                return
            }
            guard !skipping, file != nil else { return }
            if hunk != nil {
                if oldLeft > 0 || newLeft > 0 {
                    if hunkLine(line) { return }
                } else if line.first == UInt8(ascii: "\\") {
                    hunk?.lines.append(Self.noNewline(line))
                    return
                }
                closeHunk()
            }
            if line.starts(with: Marker.hunk), let (oldStart, oldCount, newStart, newCount) = GitParse.hunkRange(line) {
                hunk = DiffHunk(header: GitParse.decode(line), lines: [])
                oldLine = oldStart
                newLine = newStart
                oldLeft = oldCount
                newLeft = newCount
            } else if line.starts(with: Marker.old) {
                file?.oldPath = GitParse.markerPath(line.dropFirst(Marker.old.count), prefix: Marker.a)
            } else if line.starts(with: Marker.new) {
                file?.newPath = GitParse.markerPath(line.dropFirst(Marker.new.count), prefix: Marker.b)
            } else if line.starts(with: Marker.newFile) {
                file?.oldPath = nil
            } else if line.starts(with: Marker.deletedFile) {
                file?.newPath = nil
            } else if line.starts(with: Marker.renameFrom) {
                file?.oldPath = GitParse.decode(GitParse.unquote(line.dropFirst(Marker.renameFrom.count)))
            } else if line.starts(with: Marker.copyFrom) {
                file?.oldPath = GitParse.decode(GitParse.unquote(line.dropFirst(Marker.copyFrom.count)))
            } else if line.starts(with: Marker.renameTo) {
                file?.newPath = GitParse.decode(GitParse.unquote(line.dropFirst(Marker.renameTo.count)))
            } else if line.starts(with: Marker.copyTo) {
                file?.newPath = GitParse.decode(GitParse.unquote(line.dropFirst(Marker.copyTo.count)))
            } else if line.starts(with: Marker.binaryFiles) || line.elementsEqual(Marker.binaryPatch) {
                file?.isBinary = true
            }
        }

        static func noNewline(_ line: Bytes) -> DiffLine {
            DiffLine(kind: .noNewline, text: GitParse.decode(line.dropFirst(2)), oldNumber: nil, newNumber: nil)
        }

        /// One line inside a hunk with lines still to come; false if it is not a hunk line.
        mutating func hunkLine(_ line: Bytes) -> Bool {
            switch line.first {
            case UInt8(ascii: " "), nil:
                hunk?.lines.append(
                    DiffLine(kind: .context, text: GitParse.decode(line.dropFirst()), oldNumber: oldLine, newNumber: newLine))
                oldLine += 1
                newLine += 1
                oldLeft -= 1
                newLeft -= 1
            case UInt8(ascii: "-"):
                hunk?.lines.append(
                    DiffLine(kind: .removed, text: GitParse.decode(line.dropFirst()), oldNumber: oldLine, newNumber: nil))
                oldLine += 1
                oldLeft -= 1
                file?.removed += 1
            case UInt8(ascii: "+"):
                hunk?.lines.append(
                    DiffLine(kind: .added, text: GitParse.decode(line.dropFirst()), oldNumber: nil, newNumber: newLine))
                newLine += 1
                newLeft -= 1
                file?.added += 1
            case UInt8(ascii: "\\"):
                hunk?.lines.append(Self.noNewline(line))
            default:
                return false
            }
            return true
        }

        mutating func closeHunk() {
            guard var done = hunk else { return }
            hunk = nil  // before mutating `done`: its lines are not copied
            GitParse.markIntraline(&done.lines)
            file?.hunks.append(done)
            oldLeft = 0
            newLeft = 0
        }

        mutating func closeFile() {
            closeHunk()
            if let file { files.append(file) }
            file = nil
        }

        mutating func finish() -> [FileDiff] {
            closeFile()
            return files
        }
    }

    /// "@@ -a[,b] +c[,d] @@…" → (a, b, c, d); a missing count is 1.
    static func hunkRange(_ line: Bytes) -> (Int, Int, Int, Int)? {
        let parts = line.split(separator: 0x20, maxSplits: 3, omittingEmptySubsequences: true)
        guard parts.count >= 3, parts[1].first == UInt8(ascii: "-"), parts[2].first == UInt8(ascii: "+") else {
            return nil
        }
        func range(_ text: Bytes) -> (Int, Int)? {
            let numbers = text.dropFirst().split(separator: UInt8(ascii: ","), omittingEmptySubsequences: false)
            guard let start = Int(decode(numbers[0])) else { return nil }
            if numbers.count == 1 { return (start, 1) }
            guard numbers.count == 2, let count = Int(decode(numbers[1])) else { return nil }
            return (start, count)
        }
        guard let old = range(parts[1]), let new = range(parts[2]) else { return nil }
        return (old.0, old.1, new.0, new.1)
    }

    /// The path on a "--- " / "+++ " line: nil for /dev/null, else unquoted without its prefix
    /// (and without the tab git adds after a name with a space).
    static func markerPath(_ text: Bytes, prefix: [UInt8]) -> String? {
        var text = text
        if text.last == 0x09 { text = text.dropLast() }
        if text.elementsEqual(Marker.devNull) { return nil }
        return decode(strip(unquote(text)[...], prefix))
    }

    private static func strip(_ path: Bytes, _ prefix: [UInt8]) -> Bytes {
        path.starts(with: prefix) ? path.dropFirst(prefix.count) : path
    }

    /// The two paths of "diff --git a/x b/y" (either may be quoted), without their prefixes.
    /// Unquoted names with spaces are ambiguous: equal halves are preferred, then the first " b/".
    static func headerPaths(_ text: Bytes) -> (String?, String?) {
        let quote = UInt8(ascii: "\""), space = UInt8(ascii: " ")
        var old: Bytes
        var rest: Bytes
        if text.first == quote {
            let parsed = quoted(text)
            old = parsed.value[...]
            rest = parsed.rest.drop { $0 == space }
        } else if text.last == quote {
            // a/x "b/y": the last ` "` starts the second name.
            guard let open = text.indices.last(where: { $0 > text.startIndex && text[$0] == quote && text[$0 - 1] == space })
            else { return (decode(strip(text, Marker.a)), nil) }
            old = text[..<(open - 1)]
            rest = text[open...]
        } else {
            if text.count % 2 == 1 {
                let middle = text.startIndex + text.count / 2
                let first = strip(text[..<middle], Marker.a)
                let second = strip(text[(middle + 1)...], Marker.b)
                if text[middle] == space, first.elementsEqual(second) { return (decode(first), decode(second)) }
            }
            let separator = [space] + Marker.b
            guard let split = text.indices.first(where: { text[$0...].starts(with: separator) }) else {
                return (decode(strip(text, Marker.a)), nil)
            }
            old = text[..<split]
            rest = text[(split + 1)...]
        }
        return (decode(strip(old, Marker.a)), decode(strip(unquote(rest)[...], Marker.b)))
    }

    /// A C-style quoted name ("…" with \n \t \" \\ and octal escapes) unquoted; other text as is.
    static func unquote(_ text: Bytes) -> [UInt8] {
        text.first == UInt8(ascii: "\"") ? quoted(text).value : Array(text)
    }

    /// The quoted string at the start of `text` and what follows its closing quote.
    private static func quoted(_ text: Bytes) -> (value: [UInt8], rest: Bytes) {
        var bytes: [UInt8] = []
        var index = text.startIndex + 1
        let octal = UInt8(ascii: "0")...UInt8(ascii: "7")
        while index < text.endIndex {
            let byte = text[index]
            if byte == UInt8(ascii: "\"") {
                index += 1
                break
            }
            guard byte == UInt8(ascii: "\\"), index + 1 < text.endIndex else {
                bytes.append(byte)
                index += 1
                continue
            }
            let next = text[index + 1]
            index += 2
            switch next {
            case UInt8(ascii: "n"): bytes.append(0x0a)
            case UInt8(ascii: "t"): bytes.append(0x09)
            case UInt8(ascii: "r"): bytes.append(0x0d)
            case UInt8(ascii: "a"): bytes.append(0x07)
            case UInt8(ascii: "b"): bytes.append(0x08)
            case UInt8(ascii: "f"): bytes.append(0x0c)
            case UInt8(ascii: "v"): bytes.append(0x0b)
            case octal:
                var value = Int(next - UInt8(ascii: "0"))
                var digits = 1
                while digits < 3, index < text.endIndex, octal.contains(text[index]) {
                    value = value * 8 + Int(text[index] - UInt8(ascii: "0"))
                    index += 1
                    digits += 1
                }
                bytes.append(UInt8(truncatingIfNeeded: value))
            default: bytes.append(next)  // \" and \\ (and anything unknown) stand for themselves
            }
        }
        return (bytes, text[min(index, text.endIndex)...])
    }

    // MARK: intraline

    /// The longest line that gets intraline marks.
    static let intralineLimit = 500

    /// Pairs each run of removed lines with the run of added lines right after it, index by index,
    /// and marks what differs between the two lines of each pair.
    static func markIntraline(_ lines: inout [DiffLine]) {
        var index = 0
        while index < lines.count {
            guard lines[index].kind == .removed else {
                index += 1
                continue
            }
            var removed: [Int] = []
            while index < lines.count, lines[index].kind == .removed || lines[index].kind == .noNewline {
                if lines[index].kind == .removed { removed.append(index) }
                index += 1
            }
            var added: [Int] = []
            while index < lines.count, lines[index].kind == .added || lines[index].kind == .noNewline {
                if lines[index].kind == .added { added.append(index) }
                index += 1
            }
            for (old, new) in zip(removed, added) {
                guard let (oldRange, newRange) = changedRange(lines[old].text, lines[new].text) else { continue }
                if !oldRange.isEmpty { lines[old].changedRanges = [oldRange] }
                if !newRange.isEmpty { lines[new].changedRanges = [newRange] }
            }
        }
    }

    /// What differs between two lines, as character ranges in each, by tokens (runs of word
    /// characters, runs of white space, single other characters): the part between the common
    /// leading and trailing tokens. nil when a line is too long, the lines are equal, or they
    /// share nothing at either end (marking all of both says nothing).
    static func changedRange(_ old: String, _ new: String) -> (Range<Int>, Range<Int>)? {
        guard old.utf8.count <= intralineLimit * 4, new.utf8.count <= intralineLimit * 4,
            old.count <= intralineLimit, new.count <= intralineLimit, old != new
        else { return nil }
        let a = tokens(old)
        let b = tokens(new)
        var prefix = 0
        while prefix < a.count, prefix < b.count, a[prefix] == b[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < a.count - prefix, suffix < b.count - prefix, a[a.count - 1 - suffix] == b[b.count - 1 - suffix] {
            suffix += 1
        }
        guard prefix > 0 || suffix > 0 else { return nil }
        func range(_ tokens: [Substring]) -> Range<Int> {
            let start = tokens[..<prefix].reduce(0) { $0 + $1.count }
            let end = start + tokens[prefix..<(tokens.count - suffix)].reduce(0) { $0 + $1.count }
            return start..<end
        }
        return (range(a), range(b))
    }

    private enum TokenClass: Equatable { case word, space, other }

    private static func tokenClass(_ character: Character) -> TokenClass {
        if character.isLetter || character.isNumber || character == "_" { return .word }
        if character.isWhitespace { return .space }
        return .other
    }

    static func tokens(_ line: String) -> [Substring] {
        var result: [Substring] = []
        var start = line.startIndex
        var current: TokenClass?
        var index = line.startIndex
        while index < line.endIndex {
            let kind = tokenClass(line[index])
            if let current, kind != current || kind == .other {
                result.append(line[start..<index])
                start = index
            }
            current = kind
            index = line.index(after: index)
        }
        if start < line.endIndex { result.append(line[start...]) }
        return result
    }
}
