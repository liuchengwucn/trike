import Foundation
import Testing
import TrikeProtocol

private func le<T: FixedWidthInteger>(_ v: T) -> [UInt8] { withUnsafeBytes(of: v.littleEndian) { Array($0) } }

@Test func helloLayout() throws {
    let ticketBytes = (0..<16).map { UInt8($0) }
    let ticket = Data(ticketBytes).base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
    #expect(ticket.count == 22)
    #expect(try DataHandshake.hello(ticket: ticket) == [0x01] + ticketBytes)
}

@Test func ticketOfWrongLengthIsRejected() {
    #expect(throws: ProtocolViolation.self) { try DataHandshake.decodeTicket("AAAA") }
}

@Test func resumeLayout() {
    let token = (16..<32).map { UInt8($0) }
    #expect(DataHandshake.resume(token: token, received: 0x0102_0304_0506_0708) == [0x02] + token + [8, 7, 6, 5, 4, 3, 2, 1])
}

@Test func parseWelcome() throws {
    let token = (0..<16).map { UInt8($0) }
    let nonce: UInt64 = 1_234_567_890_123
    let raw: [UInt8] = [0x81] + token + [0, 0, 0] + le(UInt32(60000)) + le(nonce)
    #expect(raw.count == 32)
    #expect(try DataHandshake.parseReply(raw) == .welcome(Welcome(token: token, resumeWindowMs: 60000, nonce: nonce)))
}

@Test func parseReject() throws {
    #expect(try DataHandshake.parseReply([0x82, 0x07]) == .reject(0x07))
    #expect(DataHandshake.describeReject(0x07).contains("subprotocol"))
}

@Test(arguments: [
    [],  // empty
    [0x81] + [UInt8](repeating: 0, count: 30),  // WELCOME too short
    [0x81] + [UInt8](repeating: 0, count: 31),  // WELCOME with zero nonce
    [0x82],  // REJECT without reason
    [0x99, 0x00],  // unknown type
] as [[UInt8]])
func badHandshakeReplies(raw: [UInt8]) {
    #expect(throws: ProtocolViolation.self) { try DataHandshake.parseReply(raw) }
}
