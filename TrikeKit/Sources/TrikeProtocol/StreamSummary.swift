import Foundation

/// One normalized event, as stored in `<fixture>.expected.json`.
public struct SummaryItem: Codable, Equatable, Sendable {
    public var type: String  // "snapshot" | "vt" | "message"
    public var offset: Int
    public var length: Int?  // snapshot / vt
    public var payload: JSONValue?  // message

    public init(type: String, offset: Int, length: Int? = nil, payload: JSONValue? = nil) {
        self.type = type
        self.offset = offset
        self.length = length
        self.payload = payload
    }
}

/// Merges contiguous runs of the same data kind so different chunkings compare equal.
public func summarize(_ events: [StreamEvent]) -> [SummaryItem] {
    var out: [SummaryItem] = []
    func addData(_ kind: String, _ offset: Int, _ count: Int) {
        if let last = out.last, last.type == kind, let length = last.length, last.offset + length == offset {
            out[out.count - 1].length = length + count
        } else {
            out.append(SummaryItem(type: kind, offset: offset, length: count))
        }
    }
    for event in events {
        switch event {
        case .snapshot(let offset, let bytes): addData("snapshot", offset, bytes.count)
        case .vt(let offset, let bytes): addData("vt", offset, bytes.count)
        case .message(let offset, let payload): out.append(SummaryItem(type: "message", offset: offset, payload: payload))
        }
    }
    return out
}

/// Feeds `data` to a fresh parser in pieces of the given sizes.
public func parseChunks(nonce: UInt64, data: [UInt8], sizes: [Int]) throws -> (events: [StreamEvent], buffered: Int) {
    var parser = TerminalStreamParser(nonce: nonce)
    var events: [StreamEvent] = []
    var pos = 0
    for n in sizes {
        guard pos + n <= data.count else { break }
        events += try parser.feed(data[pos..<(pos + n)])
        pos += n
    }
    guard pos == data.count, sizes.reduce(0, +) == data.count else {
        throw ProtocolViolation("chunk sizes sum to \(sizes.reduce(0, +)) but data has \(data.count) bytes")
    }
    return (events, parser.buffered)
}

/// `<fixture>.meta.json`.
public struct RecordingMeta: Codable, Sendable {
    public var rexVersion: String
    public var apiRevision: Int
    /// Decimal string: a u64 does not fit a JSON number exactly.
    public var nonce: String
    public var frames: [Int]
    public var resumeOffsets: [Int]
    public var note: String
    public var recordedAt: String

    public init(
        rexVersion: String, apiRevision: Int, nonce: String, frames: [Int], resumeOffsets: [Int], note: String,
        recordedAt: String
    ) {
        self.rexVersion = rexVersion
        self.apiRevision = apiRevision
        self.nonce = nonce
        self.frames = frames
        self.resumeOffsets = resumeOffsets
        self.note = note
        self.recordedAt = recordedAt
    }

    enum CodingKeys: String, CodingKey {
        case rexVersion = "rex_version"
        case apiRevision = "api_revision"
        case nonce, frames
        case resumeOffsets = "resume_offsets"
        case note
        case recordedAt = "recorded_at"
    }
}
