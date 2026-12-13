import Foundation

/// A file path printed in a terminal, as tapped: the path as printed (relative, `~`
/// or absolute), and the `:line[:column]` that followed it, if any.
public struct PathCandidate: Sendable, Equatable {
    /// As printed, without wrappers and the `:line:col` suffix. Terminal content: never logged.
    public var path: String
    public var line: Int?
    public var column: Int?

    public init(path: String, line: Int? = nil, column: Int? = nil) {
        self.path = path
        self.line = line
        self.column = column
    }
}

/// What a tapped path turned out to be on the Mac (`PathTap.verify`), with the path as the Mac
/// resolved it (absolute).
public enum TappedPath: Sendable, Equatable {
    case directory(String)
    case file(String)
}

/// Finding a file path in a terminal row and checking it on the Mac. Ghostty's own
/// link detection only knows URLs and paths starting with `/`, `./` or `~/`; this finds the
/// relative ones agents print (`Update(App/Trike/Home/SessionHeader.swift)`, `src/main.rs:42:7`).
public enum PathTap {
    /// Longer tokens are not taken for paths.
    public static let maxLength = 1024
    /// How long the Mac has to say whether a tapped path exists.
    public static let verifyLimit: Duration = .milliseconds(1500)

    /// The path-like token covering `column` (a character index into `line`), or nil.
    ///
    /// Path characters are letters (any script), digits and `._-/~@+%=,:`. The token is the run of
    /// them around `column`; leading and trailing wrappers and punctuation (`,` `:` `.` `;` and
    /// brackets, quotes, backticks) are cut. A `file:` URL is read as one (`path(fromFileURL:)`).
    /// An option's `--name=` is cut; so is what follows the first `:line[:column]` that ends the
    /// token or is followed by `:` (grep's `src/x.swift:12:import Foo`); then the trailing
    /// `:line[:column]` becomes `line` / `column`. It is a candidate if it contains `/` (and is not
    /// only slashes) or looks like `name.ext`; never another URL (`://`, those are Ghostty's), a
    /// number or a version (`1.2.3`, `v1.2.3`), nor over `maxLength`.
    public static func candidate(in line: String, at column: Int) -> PathCandidate? {
        let characters = Array(line)
        guard characters.indices.contains(column), isPathCharacter(characters[column]) else { return nil }
        var start = column
        var end = column + 1
        while start > 0, isPathCharacter(characters[start - 1]) {
            start -= 1
            if end - start > maxLength { return nil }
        }
        while end < characters.count, isPathCharacter(characters[end]) {
            end += 1
            if end - start > maxLength { return nil }
        }
        return accept(String(characters[start..<end]))
    }

    /// `file://host/p%20q` → "/p q" (the host is ignored, a query or fragment dropped); nil for
    /// other schemes or no absolute path.
    public static func path(fromFileURL text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 5, trimmed.prefix(5).lowercased() == "file:" else { return nil }
        var rest = Substring(trimmed.dropFirst(5))
        if rest.hasPrefix("//") {
            rest = rest.dropFirst(2)
            // The host, up to the path's first slash.
            guard let slash = rest.firstIndex(of: "/") else { return nil }
            rest = rest[slash...]
        }
        guard rest.hasPrefix("/") else { return nil }
        if let cut = rest.firstIndex(where: { $0 == "?" || $0 == "#" }) { rest = rest[..<cut] }
        guard let path = String(rest).removingPercentEncoding, path.count > 1, path.count <= maxLength,
            !path.contains("\0")
        else { return nil }
        return path
    }

    /// A path Ghostty detected in the text (a link without a scheme): one starting with `/` or `~/`,
    /// with a trailing `:line[:column]` taken off; nil for anything else.
    public static func candidate(fromDetectedPath text: String) -> PathCandidate? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") || trimmed.hasPrefix("~/"), trimmed.count <= maxLength else { return nil }
        var token = Substring(trimmed)
        while let last = token.last, trailingPunctuation.contains(last) { token = token.dropLast() }
        let (path, line, column) = splitLineSuffix(token)
        guard path.count > 1, path.contains(where: { $0 != "/" && $0 != "~" }) else { return nil }
        return PathCandidate(path: String(path), line: line, column: column)
    }

    /// The character of `row` drawn in grid cell `cell` (from 0), counting a wide character (CJK,
    /// emoji) as two cells; nil past the row's text. `row` is a viewport row as the terminal reads
    /// it back: a wide character's second cell is not in it.
    public static func characterIndex(in row: String, cell: Int) -> Int? {
        guard cell >= 0 else { return nil }
        var reached = 0
        for (index, character) in row.enumerated() {
            reached += cellWidth(of: character)
            if cell < reached { return index }
        }
        return nil
    }

    /// Cells a character takes in the terminal grid: 2 for East Asian wide and full-width
    /// characters and emoji shown as emoji, else 1.
    public static func cellWidth(of character: Character) -> Int {
        for scalar in character.unicodeScalars {
            if scalar.properties.isEmojiPresentation || isWide(scalar.value) { return 2 }
        }
        // A text-style symbol made emoji by VS16 (U+FE0F).
        if character.unicodeScalars.count > 1, character.unicodeScalars.contains(where: { $0.value == 0xFE0F }) {
            return 2
        }
        return 1
    }

    /// Checks a tapped path on the Mac with one `list_dir` of the path itself (`list`, which
    /// resolves a relative path or `~` as the terminal's foreground program would): `ok` is a
    /// folder, `not_dir` a file. Missing, refused, failed or slower than `limit`: nil.
    public static func verify(
        _ path: String, within limit: Duration,
        list: @escaping @Sendable (String) async throws -> DirListing
    ) async -> TappedPath? {
        guard let listing = try? await withDeadline(limit, FileTransfer.listDir, { try await list(path) }) else {
            return nil
        }
        // The Mac names the path it resolved; without one, only an absolute path is known.
        let resolved = listing.path.isEmpty ? path : listing.path
        guard resolved.hasPrefix("/") else { return nil }
        switch listing.status {
        case "ok": return .directory(resolved)
        case "not_dir": return .file(resolved)
        default: return nil
        }
    }

    // MARK: rules

    private static let extraPathCharacters: Set<Character> = [".", "_", "-", "/", "~", "@", "+", "%", "=", ",", ":"]
    /// Cut from the token's start and end: path characters that only belong inside (`,` `:`), a
    /// sentence's end (`.` `;`), and wrappers.
    private static let edgeCharacters: Set<Character> = [
        ",", ":", ";", "(", ")", "[", "]", "{", "}", "<", ">", "\"", "'", "`",
    ]
    private static let trailingPunctuation: Set<Character> = [".", ",", ";", ":"]

    static func isPathCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || extraPathCharacters.contains(character)
    }

    private static func accept(_ raw: String) -> PathCandidate? {
        var token = Substring(raw)
        while let first = token.first, edgeCharacters.contains(first) { token = token.dropFirst() }
        stripTrailing(&token)
        if token.prefix(5).lowercased() == "file:" {
            return path(fromFileURL: String(token)).map { PathCandidate(path: $0) }
        }
        // `--out=build/x.txt`: the value.
        if token.hasPrefix("-"), let equals = token.firstIndex(of: "=") {
            token = token[token.index(after: equals)...]
        }
        if let end = lineSuffixEnd(in: token) {
            token = token[..<end]
            stripTrailing(&token)
        }
        let (path, line, column) = splitLineSuffix(token)
        guard !path.isEmpty, path.count <= maxLength, !path.contains("://") else { return nil }
        let isNumber = path.allSatisfy { $0.isNumber || $0 == "." || $0 == "," }
        if isNumber || isVersion(path) { return nil }
        let hasSlash = path.contains("/") && path.contains { $0 != "/" }
        guard hasSlash || isFileName(path) else { return nil }
        return PathCandidate(path: String(path), line: line, column: column)
    }

    private static func stripTrailing(_ token: inout Substring) {
        while let last = token.last, edgeCharacters.contains(last) || trailingPunctuation.contains(last) {
            token = token.dropLast()
        }
    }

    /// Where the first `:line` or `:line:column` that is followed by `:` or the token's end ends
    /// (grep and compilers: `src/x.swift:12:import`, `src/main.rs:42:7:fn`); nil if there is none.
    private static func lineSuffixEnd(in token: Substring) -> Substring.Index? {
        var index = token.startIndex
        while let colon = token[index...].firstIndex(of: ":") {
            var end = token.index(after: colon)
            var groups = 0
            while groups < 2 {
                let digits = token[end...].prefix { $0.isASCIIDigitCharacter }
                guard !digits.isEmpty else { break }
                groups += 1
                end = digits.endIndex
                // A second group: `:column`, only if digits follow the colon.
                guard groups < 2, end < token.endIndex, token[end] == ":",
                    token[token.index(after: end)...].first?.isASCIIDigitCharacter == true
                else { break }
                end = token.index(after: end)
            }
            if groups > 0, end == token.endIndex || token[end] == ":" { return end }
            index = token.index(after: colon)
        }
        return nil
    }

    /// `token` without a trailing `:line` or `:line:column`, and those numbers.
    private static func splitLineSuffix(_ token: Substring) -> (Substring, Int?, Int?) {
        var numbers: [Int] = []
        var rest = token
        while numbers.count < 2, let colon = rest.lastIndex(of: ":") {
            let digits = rest[rest.index(after: colon)...]
            guard !digits.isEmpty, digits.count <= 9, digits.allSatisfy(\.isASCIIDigitCharacter),
                let number = Int(digits)
            else { break }
            numbers.insert(number, at: 0)
            rest = rest[..<colon]
        }
        guard !numbers.isEmpty else { return (token, nil, nil) }
        return (rest, numbers[0], numbers.count > 1 ? numbers[1] : nil)
    }

    /// `name.ext`: no slash, an extension of 1–8 ASCII letters or digits after a non-empty name.
    private static func isFileName(_ path: Substring) -> Bool {
        guard !path.contains("/"), let dot = path.lastIndex(of: "."), dot > path.startIndex else { return false }
        let ext = path[path.index(after: dot)...]
        return (1...8).contains(ext.count) && ext.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    /// `1.2`, `1.2.3`, `v1.2.3`.
    private static func isVersion(_ path: Substring) -> Bool {
        var body = path
        if let first = body.first, first == "v" || first == "V" { body = body.dropFirst() }
        let parts = body.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count >= 2 && parts.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isASCIIDigitCharacter) }
    }

    /// East Asian Wide (W) and Fullwidth (F) blocks, as terminals size them.
    private static func isWide(_ value: UInt32) -> Bool {
        switch value {
        case 0x1100...0x115F, 0x231A...0x231B, 0x2329...0x232A, 0x2E80...0x303E, 0x3041...0x33FF,
            0x3400...0x4DBF, 0x4E00...0x9FFF, 0xA000...0xA4CF, 0xA960...0xA97F, 0xAC00...0xD7A3,
            0xF900...0xFAFF, 0xFE10...0xFE19, 0xFE30...0xFE6F, 0xFF00...0xFF60, 0xFFE0...0xFFE6,
            0x16FE0...0x16FE4, 0x17000...0x18AFF, 0x1B000...0x1B2FF, 0x1F200...0x1F2FF, 0x1F300...0x1F64F,
            0x1F900...0x1F9FF, 0x20000...0x2FFFD, 0x30000...0x3FFFD:
            return true
        default:
            return false
        }
    }
}

extension Character {
    fileprivate var isASCIIDigitCharacter: Bool { isASCII && isNumber }
}
