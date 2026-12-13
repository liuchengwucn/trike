import Foundation

/// Finds a program's OSC 52 clipboard reads (`ESC ] 52 ; <selection> ; ? BEL`, or ST-terminated)
/// in live output, and builds the answers.
///
/// The app answers these itself rather than through libghostty: the library's replay path (which
/// the app uses for live output, so the phone never answers a program's queries a second time)
/// drops them, and the library reads the pasteboard before it asks the host to confirm, which on
/// iOS raises the system's Allow Paste prompt before the app's own question and reads the text
/// even when the read is refused. Here the user is asked first; the pasteboard is read only after
/// they allow it. Rex's own terminal does not answer OSC 52 reads (checked on Rex 1.0.1), so the
/// phone's answer is the program's only one.
///
/// Chunks may split a sequence anywhere: the scanner carries its state across calls.
public struct ClipboardReadScanner: Sendable {
    private enum State: Sendable {
        case ground
        /// After ESC.
        case escape
        /// Inside an OSC: its first `maxBody` bytes (C0 controls left out, as the parser ignores them).
        case osc(body: [UInt8], overflow: Bool)
    }

    /// Longest OSC body still checked: `52;` + a selection (`c`, `p`, `s`, `0`–`7`, …) + `;?`.
    private static let maxBody = 24

    private var state = State.ground

    public init() {}

    /// The selections (`c`, `p`, `s0`, … or empty) of the reads whose terminator is in `chunk`, in
    /// order.
    public mutating func scan(_ chunk: [UInt8]) -> [String] {
        var reads: [String] = []
        for byte in chunk {
            switch state {
            case .ground:
                if byte == 0x1B { state = .escape }
            case .escape:
                switch byte {
                case UInt8(ascii: "]"): state = .osc(body: [], overflow: false)
                case 0x1B: break
                default: state = .ground
                }
            case .osc(var body, var overflow):
                switch byte {
                case 0x07, 0x1B:
                    if !overflow, let selection = Self.readSelection(body) { reads.append(selection) }
                    // An ESC ends the OSC and starts the next sequence (`\` for ST, or another).
                    state = byte == 0x1B ? .escape : .ground
                case 0x18, 0x1A:  // CAN, SUB: the sequence is abandoned
                    state = .ground
                case 0x00..<0x20:
                    break
                default:
                    if body.count < Self.maxBody {
                        body.append(byte)
                    } else {
                        overflow = true
                    }
                    state = .osc(body: body, overflow: overflow)
                }
            }
        }
        return reads
    }

    /// The answer to a read of `selection`: `text` (nil or empty: nothing to give, the answer for
    /// a refused read too) as `ESC ] 52 ; <selection> ; <base64> ESC \`. An empty selection is
    /// answered as `c`.
    public static func answer(selection: String, text: String?) -> [UInt8] {
        let payload = text.map { Data($0.utf8).base64EncodedString() } ?? ""
        return Array("\u{1B}]52;\(selection.isEmpty ? "c" : selection);\(payload)\u{1B}\\".utf8)
    }

    /// `52;<selection>;?` → the selection; anything else (a write, another OSC) → nil.
    private static func readSelection(_ body: [UInt8]) -> String? {
        guard body.starts(with: Array("52;".utf8)), body.last == UInt8(ascii: "?") else { return nil }
        let rest = body.dropFirst(3).dropLast()  // `<selection>;`
        guard rest.last == UInt8(ascii: ";") else { return nil }
        let selection = rest.dropLast()
        guard selection.allSatisfy({ (0x61...0x7A).contains($0) || (0x30...0x39).contains($0) }) else { return nil }
        return String(decoding: selection, as: UTF8.self)
    }
}
