/// Turns text from the native compose box into what `com.superlogical.terminal.write` sends.
public enum InputEncoder {
    public static let pasteStart = "\u{1B}[200~"
    public static let pasteEnd = "\u{1B}[201~"

    /// The text with newlines (`\n`, `\r\n`, `\r`) as `\r`, followed by `\r` when `submit` is set.
    /// With `bracketed` (the terminal has bracketed paste on, `BracketedPasteTracker`), the whole
    /// text goes as one bracketed paste and `ESC[201~` inside it is removed so it cannot end the
    /// paste early. Without it, the text goes as typed, with no markers (a program that never asked
    /// for bracketed paste would show them literally). Other control characters stay as they are.
    /// Empty text sends just the `\r` (or nothing).
    public static func encode(_ text: String, submit: Bool, bracketed: Bool = true) -> String {
        var scalars = normalizedNewlines(text)
        let enter = submit ? "\r" : ""
        guard bracketed else { return String(String.UnicodeScalarView(scalars)) + enter }
        // Scalars, not Characters: a combining mark after `~` would hide the marker from a
        // Character search. Removing one can join the pieces around it into another, so repeat.
        let marker = Array(pasteEnd.unicodeScalars)
        while let start = firstIndex(of: marker, in: scalars) {
            scalars.removeSubrange(start..<(start + marker.count))
        }
        guard !scalars.isEmpty else { return enter }
        return pasteStart + String(String.UnicodeScalarView(scalars)) + pasteEnd + enter
    }

    private static func firstIndex(of needle: [Unicode.Scalar], in hay: [Unicode.Scalar]) -> Int? {
        guard hay.count >= needle.count else { return nil }
        for i in 0...(hay.count - needle.count) where hay[i..<(i + needle.count)].elementsEqual(needle) {
            return i
        }
        return nil
    }

    private static func normalizedNewlines(_ text: String) -> [Unicode.Scalar] {
        var out: [Unicode.Scalar] = []
        var previousWasCR = false
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\n":
                if !previousWasCR { out.append("\r") }
                previousWasCR = false
            case "\r":
                out.append("\r")
                previousWasCR = true
            default:
                out.append(scalar)
                previousWasCR = false
            }
        }
        return out
    }
}

/// Follows whether the terminal has bracketed paste on (`CSI ? 2004 h` / `l`, possibly among other
/// modes: `CSI ? 1049;2004 h`). RIS (`ESC c`) turns it off. Sequences split across chunks are
/// carried over (at most 32 bytes).
public struct BracketedPasteTracker: Sendable {
    public private(set) var enabled = false
    private var carry: [UInt8] = []

    public init() {}

    public mutating func reset() {
        enabled = false
        carry = []
    }

    public mutating func feed(_ bytes: [UInt8]) {
        let data = carry + bytes
        carry = []
        var i = 0
        while i < data.count {
            guard data[i] == 0x1B else {
                i += 1
                continue
            }
            guard i + 1 < data.count else {
                carry = [0x1B]
                return
            }
            if data[i + 1] == 0x63 {  // ESC c
                enabled = false
                i += 2
                continue
            }
            guard data[i + 1] == 0x5B else {  // not CSI
                i += 1
                continue
            }
            // CSI: parameters until a final byte (0x40–0x7E). ESC, CAN or SUB cancels the sequence;
            // parsing goes on at the ESC (it may start the next sequence) or after CAN / SUB.
            var j = i + 2
            while j < data.count, !(0x40...0x7E).contains(data[j]), ![0x1B, 0x18, 0x1A].contains(data[j]) { j += 1 }
            guard j < data.count else {
                if data.count - i <= 32 { carry = Array(data[i...]) }
                return
            }
            if data[j] == 0x1B {
                i = j
                continue
            }
            if data[j] == 0x18 || data[j] == 0x1A {
                i = j + 1
                continue
            }
            let params = data[(i + 2)..<j]
            if params.first == 0x3F, data[j] == 0x68 || data[j] == 0x6C {  // ? … h / l
                let modes = String(decoding: params.dropFirst(), as: UTF8.self).split(separator: ";")
                if modes.contains("2004") { enabled = data[j] == 0x68 }
            }
            i = j + 1
        }
    }
}

/// Splits off a trailing incomplete UTF-8 sequence so it can wait for the next read.
public func splitIncompleteUTF8(_ bytes: [UInt8]) -> (complete: [UInt8], rest: [UInt8]) {
    var i = bytes.count - 1
    var steps = 0
    while i >= 0 && steps < 4 {
        let byte = bytes[i]
        if byte & 0xC0 != 0x80 {  // ASCII or a lead byte
            let need = byte >= 0xF0 ? 4 : byte >= 0xE0 ? 3 : byte >= 0xC0 ? 2 : 1
            return bytes.count - i < need ? (Array(bytes[..<i]), Array(bytes[i...])) : (bytes, [])
        }
        i -= 1
        steps += 1
    }
    return (bytes, [])
}
