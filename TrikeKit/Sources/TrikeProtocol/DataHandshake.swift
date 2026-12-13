import Foundation

/// The server sent bytes (or JSON) that break the documented format.
public struct ProtocolViolation: Error, CustomStringConvertible, Sendable {
    public let description: String
    public init(_ description: String) { self.description = description }
}

public struct Welcome: Sendable, Equatable {
    public let token: [UInt8]
    public let resumeWindowMs: UInt32
    public let nonce: UInt64

    public init(token: [UInt8], resumeWindowMs: UInt32, nonce: UInt64) {
        self.token = token
        self.resumeWindowMs = resumeWindowMs
        self.nonce = nonce
    }
}

public enum HandshakeReply: Sendable, Equatable {
    case welcome(Welcome)
    case reject(UInt8)
}

/// Data-connection handshake (the Rex server's own API document, `GET /llms.txt`, revision 31:
/// "Handshake Messages").
/// Integers are unsigned little-endian.
public enum DataHandshake {
    public static let subprotocolTerminal = "rex.data.terminal.v1"
    /// Raw bytes both ways after the WELCOME (uploads, downloads, tunnels); an empty binary message
    /// ends the sender's direction, and only a close with 1000 means the transfer completed.
    public static let subprotocolBytes = "rex.data.bytes.v1"
    public static let welcomeSize = 32

    public static func describeReject(_ code: UInt8) -> String {
        switch code {
        case 0x01: "ticket or token unknown, expired, already used, or issued to someone else"
        case 0x02: "this client already has a connection to that data source"
        case 0x03: "stream unavailable (block closed, or RESUME counted too few bytes)"
        case 0x04: "connection limit reached"
        case 0x05: "handshake malformed or late, or RESUME counted too many bytes"
        case 0x06: "server failed"
        case 0x07: "ticket or token issued for a different subprotocol"
        default: String(format: "unknown reason 0x%02x", code)
        }
    }

    /// Decodes a 22-character base64url ticket (no padding) into its 16 bytes.
    public static func decodeTicket(_ ticket: String) throws -> [UInt8] {
        var s = ticket.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        s += String(repeating: "=", count: (4 - s.count % 4) % 4)
        guard let data = Data(base64Encoded: s), data.count == 16 else {
            throw ProtocolViolation("ticket of \(ticket.count) characters does not decode to 16 bytes")
        }
        return [UInt8](data)
    }

    public static func hello(ticket: String) throws -> [UInt8] {
        [0x01] + (try decodeTicket(ticket))
    }

    public static func resume(token: [UInt8], received: UInt64) -> [UInt8] {
        precondition(token.count == 16, "reconnect token must be 16 bytes")
        return [0x02] + token + littleEndianBytes(received)
    }

    public static func parseReply(_ bytes: [UInt8]) throws -> HandshakeReply {
        guard let kind = bytes.first else { throw ProtocolViolation("empty handshake reply") }
        switch kind {
        case 0x81:
            guard bytes.count == welcomeSize else {
                throw ProtocolViolation("WELCOME is \(bytes.count) bytes, expected \(welcomeSize)")
            }
            // 1 type byte + 16 token bytes + 3 zero bytes, then u32 resume window, u64 nonce.
            let window: UInt32 = readLittleEndian(bytes, at: 20)
            let nonce: UInt64 = readLittleEndian(bytes, at: 24)
            guard nonce != 0 else { throw ProtocolViolation("WELCOME carries a zero nonce") }
            return .welcome(Welcome(token: Array(bytes[1..<17]), resumeWindowMs: window, nonce: nonce))
        case 0x82:
            guard bytes.count >= 2 else { throw ProtocolViolation("REJECT without a reason byte") }
            return .reject(bytes[1])
        default:
            throw ProtocolViolation(String(format: "unexpected handshake reply type 0x%02x", kind))
        }
    }
}

func littleEndianBytes<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
    withUnsafeBytes(of: value.littleEndian) { Array($0) }
}

func readLittleEndian<T: FixedWidthInteger & UnsignedInteger>(_ bytes: [UInt8], at offset: Int) -> T {
    var value: T = 0
    for i in 0..<MemoryLayout<T>.size {
        value |= T(bytes[offset + i]) << (8 * i)
    }
    return value
}
