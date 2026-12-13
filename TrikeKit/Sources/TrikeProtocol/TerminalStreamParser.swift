import Foundation

public enum StreamEvent: Sendable, Equatable {
    /// Bytes of the opening Ghostty snapshot (everything before the first Rex message).
    case snapshot(offset: Int, bytes: [UInt8])
    /// A nonce-tagged `ESC _ rex1;<nonce>;<json> ESC \` message; offset is where ESC starts.
    case message(offset: Int, payload: JSONValue)
    /// Ordinary terminal output after the first Rex message.
    case vt(offset: Int, bytes: [UInt8])
}

/// Push parser for the bytes that follow WELCOME on a `rex.data.terminal.v1` connection.
///
/// `feed` may be called with any chunking; the results, merged with `summarize`, are identical
/// (including whether it throws). Only a tail that could be the start of a Rex message is held
/// back between calls. A thrown error is fatal: discard the parser and treat the connection as broken.
public struct TerminalStreamParser: Sendable {
    /// Largest allowed Rex message, counted from its ESC up to (excluding) the terminator.
    public static let maxPendingMessage = 1 << 20
    static let terminator: [UInt8] = [0x1B, 0x5C]  // ESC \

    private let marker: [UInt8]
    private var buffer: [UInt8] = []
    private var position = 0  // stream offset of buffer[0]
    public private(set) var inSnapshot = true

    public init(nonce: UInt64) {
        marker = Array("\u{1B}_rex1;\(nonce);".utf8)
    }

    /// Bytes received but not yet emitted (a possible partial Rex message).
    public var buffered: Int { buffer.count }

    /// Throwing is fatal for the stream: events produced earlier in the same call are lost and
    /// every later `feed` throws again, so discard the parser and treat the connection as broken.
    public mutating func feed(_ chunk: some Collection<UInt8>) throws -> [StreamEvent] {
        buffer.append(contentsOf: chunk)
        var events: [StreamEvent] = []
        var cursor = 0
        while cursor < buffer.count {
            guard let start = Self.find(marker, in: buffer, from: cursor) else {
                let keep = Self.heldTail(of: buffer, from: cursor, marker: marker)
                appendData(to: &events, from: cursor, to: buffer.count - keep)
                cursor = buffer.count - keep
                break
            }
            appendData(to: &events, from: cursor, to: start)
            cursor = start
            let bodyStart = start + marker.count
            guard let end = Self.find(Self.terminator, in: buffer, from: bodyStart) else {
                // The terminator can start no earlier than the last buffered byte, so the message
                // is at least buffer.count - 1 - start bytes: the same bound the complete check uses.
                if buffer.count - 1 - start > Self.maxPendingMessage { throw oversized(at: start) }
                break
            }
            if end - start > Self.maxPendingMessage { throw oversized(at: start) }
            let offset = position + start
            let payload = try Self.decodeMessage(buffer[bodyStart..<end], offset: offset)
            events.append(.message(offset: offset, payload: payload))
            inSnapshot = false
            cursor = end + Self.terminator.count
        }
        buffer.removeFirst(cursor)
        position += cursor
        return events
    }

    private func oversized(at start: Int) -> ProtocolViolation {
        ProtocolViolation("Rex message at offset \(position + start) exceeds \(Self.maxPendingMessage) bytes")
    }

    private func appendData(to events: inout [StreamEvent], from lower: Int, to upper: Int) {
        guard upper > lower else { return }
        let bytes = Array(buffer[lower..<upper])
        let offset = position + lower
        events.append(inSnapshot ? .snapshot(offset: offset, bytes: bytes) : .vt(offset: offset, bytes: bytes))
    }

    static func find(_ needle: [UInt8], in hay: [UInt8], from: Int) -> Int? {
        if hay.count - from < needle.count { return nil }
        let first = needle[0]
        var i = from
        let last = hay.count - needle.count
        while i <= last {
            if hay[i] == first {
                var j = 1
                while j < needle.count && hay[i + j] == needle[j] { j += 1 }
                if j == needle.count { return i }
            }
            i += 1
        }
        return nil
    }

    /// Length of the longest suffix of hay[from...] that is a proper prefix of the marker.
    /// The marker contains ESC only at index 0, so the candidate starts at the last ESC
    /// within the final marker.count - 1 bytes.
    static func heldTail(of hay: [UInt8], from: Int, marker: [UInt8]) -> Int {
        let lower = max(from, hay.count - (marker.count - 1))
        var i = hay.count - 1
        while i >= lower {
            if hay[i] == 0x1B {
                let tail = hay[i...]
                return marker.starts(with: tail) ? tail.count : 0
            }
            i -= 1
        }
        return 0
    }

    static func decodeMessage(_ raw: ArraySlice<UInt8>, offset: Int) throws -> JSONValue {
        let preview = String(decoding: raw.prefix(200), as: UTF8.self)
        let value: JSONValue
        do {
            value = try JSONValue.parse(Data(raw))
        } catch {
            throw ProtocolViolation("Rex message at offset \(offset) is not JSON: \(preview)")
        }
        guard value["type"]?.stringValue != nil else {
            throw ProtocolViolation("Rex message at offset \(offset) has no string type: \(preview)")
        }
        return value
    }
}
