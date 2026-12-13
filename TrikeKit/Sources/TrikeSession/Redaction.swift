import Foundation

/// Hides what identifies the user's machines in a diagnostics report: every line of
/// the report goes through `redact` before it leaves the phone.
public enum Redaction {
    public static let placeholder = "<hidden>"

    /// Replaces things that identify the user's machines: URLs' hosts, *.ts.net names, IPv4/IPv6
    /// addresses, MagicDNS names, and the given extra words (host names, tailnet name) with "<hidden>".
    ///
    /// A URL keeps its scheme, port and path (`wss://<hidden>:7297/api`); its user info goes with
    /// the host. Extra words match case-insensitively and only as whole words (not inside a
    /// longer word), longest first; empty ones are skipped.
    ///
    /// Compiles the words each call: for many lines, make one `redactor(extra:)` and reuse it.
    public static func redact(_ line: String, extra: [String]) -> String {
        redactor(extra: extra)(line)
    }

    /// `redact(_:extra:)` with the extra words compiled once (a single alternation, longest
    /// first), for every line of a report.
    public static func redactor(extra: [String]) -> @Sendable (String) -> String {
        let words = Set(extra.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }).filter { !$0.isEmpty }
            .sorted(by: longestFirst)
        let wordPattern: NSRegularExpression? =
            words.isEmpty
            ? nil
            : try? NSRegularExpression(
                pattern: "(?<![\\p{L}\\p{N}_])(?:"
                    + words.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
                    + ")(?![\\p{L}\\p{N}_])",
                options: [.caseInsensitive])
        let compiled = Compiled(words: wordPattern)
        return { line in compiled.apply(line) }
    }

    /// The patterns of one redactor. `NSRegularExpression` is immutable and safe to share.
    private final class Compiled: @unchecked Sendable {
        let words: NSRegularExpression?
        init(words: NSRegularExpression?) { self.words = words }

        func apply(_ line: String) -> String {
            var text = line
            for (pattern, template) in Redaction.patterns {
                text = pattern.stringByReplacingMatches(
                    in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
            }
            if let words {
                text = words.stringByReplacingMatches(
                    in: text, range: NSRange(text.startIndex..., in: text),
                    withTemplate: NSRegularExpression.escapedTemplate(for: Redaction.placeholder))
            }
            return text
        }
    }

    /// The words a host contributes to `extra`: its name, its address as typed, and the address's
    /// host part (`ws://mac-rex:7297` → `mac-rex`), so a bare mention is hidden too.
    public static func words(name: String, address: String) -> [String] {
        var words = [name, address]
        if let host = URL(string: address)?.host(percentEncoded: false) { words.append(host) }
        return words
    }

    private static func longestFirst(_ a: String, _ b: String) -> Bool {
        a.count != b.count ? a.count > b.count : a < b
    }

    /// Hex group of an IPv6 address.
    private static let hex = "[0-9A-Fa-f]{1,4}"

    /// In order: URL hosts first (so the rest sees `<hidden>`), then tailnet names, then raw
    /// addresses. Compiled once; `NSRegularExpression` is immutable and safe to share.
    fileprivate static let patterns: [(NSRegularExpression, String)] = {
        let hidden = NSRegularExpression.escapedTemplate(for: placeholder)
        let sources: [(String, String)] = [
            // scheme://[user[:password]@]host — the host a bracketed IPv6 address or a name.
            ("(?i)\\b([a-z][a-z0-9+.-]*://)(?:[^\\s/?#@]*@)?(?:\\[[^\\]\\s]*\\]|[^\\s/?#:\\[\\]@\"'<>]+)", "$1" + hidden),
            // Tailnet names: MagicDNS (`mac.tail1234.ts.net`) and the older `*.beta.tailscale.net`.
            ("(?i)(?<![\\p{L}\\p{N}_-])[a-z0-9-]+(?:\\.[a-z0-9-]+)*\\.(?:ts\\.net|tailscale\\.net)\\b", hidden),
            // An IPv6 address ending in IPv4 (`::ffff:1.2.3.4`, `64:ff9b::10.0.0.1`), whole.
            (
                "(?<![0-9A-Fa-f:.])(?:[0-9A-Fa-f]{0,4}:){2,6}(?:\\d{1,3}\\.){3}\\d{1,3}(?![0-9]|\\.\\d)",
                hidden
            ),
            // IPv6: eight groups, or a compressed form with `::` and at least one group (so times
            // like 10:00:00 and a lone `::` stay). An optional zone (`%en0`).
            (
                "(?<![0-9A-Fa-f:.])(?:(?:\(hex):){7}\(hex)|(?:\(hex):){1,7}:(?:\(hex)(?::\(hex)){0,6})?|::\(hex)(?::\(hex)){0,6})(?:%[0-9A-Za-z]+)?(?![0-9A-Fa-f:])",
                hidden
            ),
            // IPv4 (also the tail of an IPv4-mapped IPv6 address).
            ("(?<![0-9.])(?:\\d{1,3}\\.){3}\\d{1,3}(?![0-9]|\\.\\d)", hidden),
        ]
        return sources.map { source, template in
            // The patterns are fixed: a failure is a programming error caught by the tests.
            (try! NSRegularExpression(pattern: source), template)
        }
    }()
}

/// The rolling log's trimming (the last 6 hours, at most 5 MB). Pure, for `Log.swift`.
/// A line is `ISO8601 [category] message`.
public enum LogTrim {
    /// What to keep of `lines` (oldest first) at `now`: lines older than `maxAge` go; if what is
    /// left is still over `maxBytes`, the oldest half of it (by size) goes too. A line without a
    /// readable time counts as old as the line before it (as old as anything at the start).
    public static func trimmed(_ lines: [Substring], now: Date, maxAge: TimeInterval, maxBytes: Int) -> [Substring] {
        let cutoff = now.addingTimeInterval(-maxAge)
        var start = 0
        var expired = true
        for (index, line) in lines.enumerated() {
            if let date = date(of: line) { expired = date < cutoff }
            if expired { start = index + 1 } else { break }
        }
        var kept = Array(lines[start...])
        let bytes = kept.reduce(0) { $0 + $1.utf8.count + 1 }
        if bytes > maxBytes {
            var dropped = 0
            var drop = 0
            while drop < kept.count, dropped < bytes / 2 {
                dropped += kept[drop].utf8.count + 1
                drop += 1
            }
            kept.removeFirst(drop)
        }
        return kept
    }

    /// The time at the start of a log line, if it has one.
    public static func date(of line: Substring) -> Date? {
        guard let space = line.firstIndex(of: " ") else { return nil }
        return try? Date(String(line[..<space]), strategy: timeStyle)
    }

    /// A log line's time: ISO 8601 in UTC with milliseconds (`2026-12-13T10:00:00.123Z`).
    public static func timestamp(_ date: Date) -> String {
        date.formatted(timeStyle)
    }

    private static let timeStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
}
