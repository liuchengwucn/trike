import Foundation
import Testing

@testable import TrikeClient
@testable import TrikeSession

// MARK: Redaction

@Test func redactsATailnetURLsHost() {
    #expect(Redaction.redact("wss://mac-rex.tail1234.ts.net/api", extra: []) == "wss://<hidden>/api")
}

@Test func redactsIPv4AndIPv6Addresses() {
    #expect(Redaction.redact("100.101.102.103", extra: []) == "<hidden>")
    #expect(Redaction.redact("fd7a:115c::1", extra: []) == "<hidden>")
    #expect(Redaction.redact("fd7a:115c:a1e0:ab12:4843:cd96:6258:b240", extra: []) == "<hidden>")
    #expect(Redaction.redact("peer at 192.168.1.20 and ::1 and fe80::1%en0.", extra: [])
        == "peer at <hidden> and <hidden> and <hidden>.")
}

@Test func redactsIPv4MappedIPv6Whole() {
    #expect(Redaction.redact("from ::ffff:192.168.1.20 now", extra: []) == "from <hidden> now")
    #expect(Redaction.redact("::FFFF:10.0.0.1", extra: []) == "<hidden>")
    #expect(Redaction.redact("nat64 64:ff9b::100.64.0.1.", extra: []) == "nat64 <hidden>.")
}

@Test func aRedactorIsFastOnAWholeReport() {
    let words = (0..<40).map { "host-name-\($0)" }
    let lines = (0..<2000).map {
        "2026-12-13T10:00:00.123Z [control] h:0f3a9c21 connect \($0) to wss://mac.tail1234.ts.net:7297/api via 100.64.0.\($0 % 250) host-name-\($0 % 40)"
    }
    let start = ContinuousClock.now
    let redact = Redaction.redactor(extra: words)
    let out = lines.map(redact)
    let elapsed = ContinuousClock.now - start
    #expect(elapsed < .seconds(1))
    #expect(out[7] == "2026-12-13T10:00:00.123Z [control] h:0f3a9c21 connect 7 to wss://<hidden>:7297/api via <hidden> <hidden>")
}

@Test func redactsExtraWordsCaseInsensitively() {
    #expect(Redaction.redact("Connected to Studio-Mac now", extra: ["studio-mac"]) == "Connected to <hidden> now")
    // Whole words only: a name inside a longer word stays.
    #expect(Redaction.redact("macintosh mac", extra: ["Mac"]) == "macintosh <hidden>")
    // Longest first: the longer phrase is hidden whole.
    #expect(Redaction.redact("my mac mini", extra: ["mac", "my mac mini"]) == "<hidden>")
    // Empty words do nothing; special characters are literal.
    #expect(Redaction.redact("a.b and axb", extra: ["", "a.b"]) == "<hidden> and axb")
}

@Test func leavesALineWithoutSecretsUnchanged() {
    let line = "2026-12-13T10:00:00.123Z [block] 0f3a9c21 RESUME failed, trying again in 2.0 seconds: closed with code 1006"
    #expect(Redaction.redact(line, extra: ["work", "home"]) == line)
    let version = "App: Trike 0.1.0 (1), iOS 26.3, Device: iPhone17,3"
    #expect(Redaction.redact(version, extra: []) == version)
}

@Test func redactsURLsWithPortsCredentialsAndBracketedIPv6() {
    #expect(Redaction.redact("ws://127.0.0.1:7297", extra: []) == "ws://<hidden>:7297")
    #expect(Redaction.redact("socks5://user:pass@127.0.0.1:1080/x", extra: []) == "socks5://<hidden>:1080/x")
    #expect(Redaction.redact("ws://[fd7a:115c::1]:7297/api/control", extra: []) == "ws://<hidden>:7297/api/control")
    #expect(Redaction.redact("ws://mac-rex:7297", extra: []) == "ws://<hidden>:7297")
}

@Test func redactsBareTailnetNames() {
    #expect(Redaction.redact("tailnet tail1234.ts.net up", extra: []) == "tailnet <hidden> up")
    #expect(Redaction.redact("MAC.TAIL1234.TS.NET.", extra: []) == "<hidden>.")
    #expect(Redaction.redact("old box.example.beta.tailscale.net", extra: []) == "old <hidden>")
}

@Test func hostWordsIncludeTheAddressesHost() {
    let words = Redaction.words(name: "Studio", address: "ws://mac-rex:7297")
    #expect(words.contains("Studio"))
    #expect(words.contains("mac-rex"))
    #expect(Redaction.redact("mac-rex answered", extra: words) == "<hidden> answered")
}

// MARK: Log lines

@Test func errorDescriptionsForTheLogCarryNoAddressOrText() {
    let rex = TrikeLog.describe(RexError(method: "session.attach", error: ["code": "not_found", "message": "/Users/me/secret"]))
    #expect(rex == "rex error not_found on session.attach")
    #expect(TrikeLog.describe(ConnectionClosed(code: 1006, reason: "bye 10.0.0.1", underlying: "host 10.0.0.1")) == "closed with code 1006")
    #expect(TrikeLog.describe(CancellationError()) == "cancelled")
    #expect(
        TrikeLog.describe(ConnectionClosed(code: 0, reason: nil, underlying: "x 10.0.0.1", systemError: "posix 61"))
            == "closed with code 0 (posix 61)")
    #expect(!TrikeLog.describe(URLError(.cannotFindHost)).contains("."))
}

@Test func endpointDescriptionHidesTheHost() throws {
    #expect(try ServerEndpoint("wss://mac-rex.tail1234.ts.net").description == "wss://<hidden>")
}

// MARK: LogTrim

private let now = Date(timeIntervalSince1970: 1_800_000_000)

private func line(_ secondsAgo: TimeInterval, _ text: String = "x") -> Substring {
    Substring("\(LogTrim.timestamp(now.addingTimeInterval(-secondsAgo))) [test] \(text)")
}

@Test func logTimestampsRoundTrip() {
    let date = Date(timeIntervalSince1970: 1_800_000_000.25)
    let stamp = LogTrim.timestamp(date)
    #expect(stamp == "2027-01-15T08:00:00.250Z")
    #expect(LogTrim.date(of: Substring("\(stamp) [a] b")) == date)
    #expect(LogTrim.date(of: "no time here") == nil)
}

@Test func trimDropsLinesOlderThanTheAge() {
    let lines = [line(8 * 3600, "a"), Substring("continued"), line(7 * 3600, "b"), line(3600, "c"), line(0, "d")]
    let kept = LogTrim.trimmed(lines, now: now, maxAge: 6 * 3600, maxBytes: 1_000_000)
    #expect(kept == [line(3600, "c"), line(0, "d")])
}

@Test func trimKeepsEverythingWithinLimits() {
    let lines = [line(60), line(30), line(0)]
    #expect(LogTrim.trimmed(lines, now: now, maxAge: 6 * 3600, maxBytes: 1_000_000) == lines)
}

@Test func trimDropsTheOldestHalfWhenTooLarge() {
    let lines = (0..<10).map { line(Double(10 - $0), String(repeating: "x", count: 100)) }
    let bytes = lines.reduce(0) { $0 + $1.utf8.count + 1 }
    let kept = LogTrim.trimmed(lines, now: now, maxAge: 6 * 3600, maxBytes: bytes - 1)
    #expect(kept == Array(lines.suffix(5)))
}
