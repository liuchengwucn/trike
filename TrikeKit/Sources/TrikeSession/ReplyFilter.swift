/// Drops the answers a local terminal emulator gives to queries in the remote output, and passes
/// everything the user typed (keys, paste, mouse, focus) on unchanged.
///
/// The remote terminal (Rex's own) already answered every query; forwarding a second answer gives
/// the program wrong data (e.g. a size report for this window) or leaves late replies as text in
/// the shell (nvim drew two status lines for the wrong size; a late DA1 reply landed in zsh as
/// `^[[?62;22;52c`). `receiveReplay` already drops most replies inside libghostty; this catches
/// the reports that bypass its parser (`CSI 48;…t`, `CSI ?997;…n`, …).
///
/// Bytes may arrive in any chunking. An incomplete CSI/DCS/OSC (or a lone ESC) at the end of a
/// chunk is held back until the next chunk completes it, or until `flush()`, which the caller
/// runs after `pendingFlushDelay` when no more bytes came. With a final `flush()`, every chunking
/// of the same bytes gives the same output (for sequences within the hold caps: 32 bytes for a
/// CSI, 4096 for a DCS/OSC).
///
/// Caller contract (the terminal view's write callback runs on another thread):
/// - Run `filter` and `flush` in one serial domain, and enqueue their outputs in call order.
/// - After each `filter`, (re)arm one timer for `pendingFlushDelay`. A timer armed for an earlier
///   hold must not fire `flush()` once newer bytes arrived: cancel it, or tag it with a generation
///   counter bumped on every `filter` (as `BlockSession` and `trike-cli mirror` do). Otherwise a
///   stale timer can flush the first half of a reply as typed text.
/// - Before sending input that bypasses the filter (a compose box paste), send `flushTyped()`'s
///   output first, so a held Escape key is not overtaken. Don't call `flush()` for that: it would
///   forward a held partial reply as typed text.
/// - A plain (non-kitty) Escape key therefore reaches the server about 50 ms late.
public struct ReplyFilter: Sendable {
    /// Bytes held back from the end of the last chunk.
    private var carry: [UInt8] = []
    /// Replies dropped so far (for logging).
    public private(set) var droppedReplies = 0

    public init() {}

    /// The bytes of `chunk` (after anything held back) to forward, in order.
    public mutating func filter(_ chunk: [UInt8]) -> [UInt8] {
        process(carry + chunk, flushing: false)
    }

    /// Forwards whatever is held back, as typed bytes.
    public mutating func flush() -> [UInt8] {
        process(carry, flushing: true)
    }

    /// Forwards what is held back only if it can only be typed input: a lone ESC (the Escape key),
    /// or the start of an SGR mouse report (`CSI <`), which no reply begins with. Anything else
    /// (the start of a CSI, DCS or OSC that may still turn out to be a reply) stays held for the
    /// next `filter` or `flush`, and this returns nothing.
    public mutating func flushTyped() -> [UInt8] {
        let isLoneEscape = carry == [0x1B]
        let isMouse = carry.starts(with: [0x1B, UInt8(ascii: "["), UInt8(ascii: "<")])
        guard isLoneEscape || isMouse else { return [] }
        return flush()
    }

    /// How long to wait for the rest of a held-back sequence before `flush()`; nil if nothing is
    /// held. 50 ms for ESC or a CSI (the Escape key, or Alt-[), 1 s for a DCS/OSC.
    public var pendingFlushDelay: Duration? {
        guard !carry.isEmpty else { return nil }
        let isControlString = carry.count > 1 && carry[1] != UInt8(ascii: "[")
        return isControlString ? .seconds(1) : .milliseconds(50)
    }

    private mutating func process(_ bytes: [UInt8], flushing: Bool) -> [UInt8] {
        carry = []
        var out: [UInt8] = []
        var i = 0
        while i < bytes.count {
            // A lone ESC at the end may be the start of a sequence split across chunks.
            let trailingEscape = !flushing && i == bytes.count - 1 && bytes[i] == 0x1B
            guard !trailingEscape,
                let (key, length) = scanInputKey(bytes, at: i) ?? (flushing ? (.other, bytes.count - i) : nil)
            else {
                carry = Array(bytes[i...])
                break
            }
            if key == .reply {
                droppedReplies += 1
            } else {
                out += bytes[i..<(i + length)]
            }
            i += length
        }
        return out
    }
}

/// Whether a chunk the local terminal wrote holds anything the user did (a key, a paste, a mouse
/// event): false when it is only the terminal's automatic answers (`InputKey.reply`, and OSC 52
/// clipboard answers) and focus reports (`CSI I` / `CSI O`, sent when an alert takes the keyboard
/// and gives it back). A chunk that ends inside a sequence is judged by what came before it (a
/// reply split across writes is not taken for typing).
public func isUserInput(_ bytes: [UInt8]) -> Bool {
    let clipboardAnswer: [UInt8] = [0x1B, UInt8(ascii: "]"), UInt8(ascii: "5"), UInt8(ascii: "2"), UInt8(ascii: ";")]
    var i = 0
    while i < bytes.count {
        guard let (key, length) = scanInputKey(bytes, at: i) else { return false }
        let unit = bytes[i..<(i + length)]
        let isFocusReport =
            length == 3 && unit.starts(with: [0x1B, UInt8(ascii: "[")])
            && (unit.last == UInt8(ascii: "I") || unit.last == UInt8(ascii: "O"))
        if key != .reply, !isFocusReport, !(length > clipboardAnswer.count && unit.starts(with: clipboardAnswer)) {
            return true
        }
        i += length
    }
    return false
}

/// What one unit of terminal input is.
public enum InputKey: Equatable, Sendable {
    /// Ctrl-]: 0x1D, kitty `CSI 93;5u` / `CSI 93;5:1u`, or modifyOtherKeys `CSI 27;5;93~`.
    case controlBracket
    /// A plain byte, or an unmodified kitty `CSI <code> u` (sent only in report-all-keys mode).
    case letter(UInt8)
    /// A kitty key-release event (`CSI ... ; mods:3 u`).
    case release
    /// The terminal answering a query (DA, DECRPM, DSR, CPR, window reports, any DCS or OSC but an
    /// OSC 52 clipboard answer).
    case reply
    case other
}

/// Longest DCS/OSC held back while waiting for its terminator.
public let maxHeldControlString = 4096

/// The key or reply starting at `start` and its length in bytes, or nil if `bytes` ends inside a
/// CSI, DCS or OSC sequence. A lone ESC at the end is returned as a key (it is usually the Escape key).
public func scanInputKey(_ bytes: [UInt8], at start: Int) -> (key: InputKey, length: Int)? {
    let byte = bytes[start]
    if byte == 0x1D { return (.controlBracket, 1) }
    guard byte == 0x1B else { return (.letter(byte), 1) }
    guard start + 1 < bytes.count else { return (.other, 1) }
    switch bytes[start + 1] {
    case UInt8(ascii: "["): return scanCSI(bytes, at: start)
    case UInt8(ascii: "P"), UInt8(ascii: "]"): return scanControlString(bytes, at: start)
    default: return (.other, 1)
    }
}

/// DCS (`ESC P`) or OSC (`ESC ]`) up to ST (`ESC \`), or BEL for OSC. Terminals send these only as
/// replies. A control byte inside (Alt-P / Alt-] followed by Enter, say) means it is not one; then
/// the ESC is returned on its own and the rest is read as keys.
///
/// One reply is passed on: OSC 52, the clipboard's text for a program's clipboard read. Rex's own
/// terminal does not answer those (Rex 1.0.1), and the app answers one only after asking the user
/// (`ClipboardReadScanner`, `ClipboardAsking`). A program can still get more than one answer:
/// - two clients (two phones, or the phone and another Rex client that answers) both watching the
///   pane each answer the same read;
/// - `trike-cli mirror` forwards its local terminal's answer, given by that terminal's own policy;
/// - an answer that comes after the program stopped waiting arrives as typed text. The app sends
///   nothing for a read answered, allowed or refused, more than 30 s after it arrived
///   (`ClipboardAnswer.drop`); a refusal within that time is an empty answer at once.
private func scanControlString(_ bytes: [UInt8], at start: Int) -> (key: InputKey, length: Int)? {
    let isOSC = bytes[start + 1] == UInt8(ascii: "]")
    func reply(_ length: Int) -> (key: InputKey, length: Int) {
        let isClipboard = isOSC && bytes[(start + 2)...].starts(with: Array("52;".utf8))
        return (isClipboard ? .other : .reply, length)
    }
    var i = start + 2
    while i < bytes.count {
        switch bytes[i] {
        case 0x07 where isOSC:
            return reply(i - start + 1)
        case 0x1B:
            guard i + 1 < bytes.count else { return i - start < maxHeldControlString ? nil : (.other, 1) }
            return bytes[i + 1] == UInt8(ascii: "\\") ? reply(i - start + 2) : (.other, 1)
        case 0x00..<0x20, 0x7F:
            return (.other, 1)
        default:
            i += 1
        }
    }
    return i - start < maxHeldControlString ? nil : (.other, 1)
}

/// CSI: an optional private prefix (`<=>?`), parameter bytes (0x30-0x3F), intermediates (0x20-0x2F)
/// and a final byte (0x40-0x7E).
private func scanCSI(_ bytes: [UInt8], at start: Int) -> (key: InputKey, length: Int)? {
    var end = start + 2
    while end < bytes.count, (0x20...0x3F).contains(bytes[end]) { end += 1 }
    guard end < bytes.count else { return end - start <= 32 ? nil : (.other, 1) }
    guard (0x40...0x7E).contains(bytes[end]) else { return (.other, 1) }
    let length = end - start + 1
    let body = bytes[(start + 2)..<end]
    let final = Character(Unicode.Scalar(bytes[end]))
    let prefix = body.first.flatMap { (0x3C...0x3F).contains($0) ? Character(Unicode.Scalar($0)) : nil }
    let intermediates = String(decoding: body.filter { (0x20...0x2F).contains($0) }, as: UTF8.self)
    let paramText = String(
        decoding: body.filter { (0x30...0x3F).contains($0) }.dropFirst(prefix == nil ? 0 : 1), as: UTF8.self)
    if isTerminalReply(prefix: prefix, params: paramText, intermediates: intermediates, final: final) {
        return (.reply, length)
    }
    guard prefix == nil else { return (.other, length) }  // e.g. SGR mouse `CSI < … M`
    let params = paramText
        .split(separator: ";", omittingEmptySubsequences: false)
        .map { $0.split(separator: ":", omittingEmptySubsequences: false).map { Int($0) } }
    func field(_ i: Int, _ j: Int = 0) -> Int? { i < params.count && j < params[i].count ? params[i][j] : nil }
    // Modifier fields are 1 + bitmask (ctrl = 4); ignore caps lock (64) and num lock (128).
    func modifiers(_ value: Int?) -> Int { ((value ?? 1) - 1) & ~(64 | 128) }
    switch final {
    case "u":  // kitty: CSI code[:alternates] ; modifiers[:event] [; text] u
        if field(1, 1) == 3 { return (.release, length) }
        if field(0) == 93 && modifiers(field(1)) == 4 { return (.controlBracket, length) }
        if let code = field(0), (0x20..<0x7F).contains(code), modifiers(field(1)) == 0 {
            return (.letter(UInt8(code)), length)
        }
        return (.other, length)
    case "~":  // modifyOtherKeys: CSI 27 ; modifiers ; code ~
        let isControlBracket = field(0) == 27 && modifiers(field(1)) == 4 && field(2) == 93
        return (isControlBracket ? .controlBracket : .other, length)
    default:
        return (.other, length)
    }
}

/// CSI sequences a terminal sends only in answer to a query. Keys, mouse, focus and bracketed
/// paste never match.
private func isTerminalReply(prefix: Character?, params: String, intermediates: String, final: Character) -> Bool {
    let fields = params.split(separator: ";", omittingEmptySubsequences: false)
    let allDigits = fields.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isASCIIDigit) }
    if intermediates == "$" { return final == "y" }  // DECRPM: CSI [?] mode ; value $ y
    guard intermediates.isEmpty else { return false }
    switch (prefix, final) {
    case ("?", "c"), (">", "c"), ("=", "c"): return true  // DA1 / DA2 / DA3
    case ("?", "u"): return allDigits  // kitty flags; key events have no `?`
    case ("?", "n"): return true  // DEC-private DSR replies, incl. color scheme `?997;1n`
    case (nil, "n"): return params == "0" || params == "3"  // DSR status
    case (nil, "t"): return allDigits  // window reports: in-band size (48), 4/8/… t
    // CPR. `CSI 1 ; <mod> R` is a modified F3, so a cursor on row or column 1 is not recognised.
    case (nil, "R"): return fields.count == 2 && allDigits && !fields.contains("1")
    default: return false
    }
}

extension Character {
    fileprivate var isASCIIDigit: Bool { ("0"..."9").contains(self) }
}
