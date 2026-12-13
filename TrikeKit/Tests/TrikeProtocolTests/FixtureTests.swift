import Foundation
import Testing
import TrikeProtocol

private let fixturesDir = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()  // TrikeProtocolTests
    .deletingLastPathComponent()  // Tests
    .deletingLastPathComponent()  // TrikeKit
    .deletingLastPathComponent()  // repository root
    .appending(path: "fixtures/terminal-stream")

private func fixtureNames() -> [String] {
    let files = (try? FileManager.default.contentsOfDirectory(atPath: fixturesDir.path)) ?? []
    return files.filter { $0.hasSuffix(".bin") }.map { String($0.dropLast(4)) }.sorted()
}

enum Chunking: String, CaseIterable, Sendable {
    case frames, bytewise, random
}

private struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

private func chunkSizes(_ chunking: Chunking, length: Int, frames: [Int]) -> [Int] {
    switch chunking {
    case .frames: return frames
    case .bytewise: return Array(repeating: 1, count: length)
    case .random:
        var rng = SplitMix64(state: 1234)
        var sizes: [Int] = []
        var left = length
        while left > 0 {
            let n = min(left, Int.random(in: 1...4096, using: &rng))
            sizes.append(n)
            left -= n
        }
        return sizes
    }
}

@Test func fixturesExist() throws {
    try #require(!fixtureNames().isEmpty, "no fixtures in \(fixturesDir.path)")
}

/// Every resume offset must fall on a message boundary within the recording.
@Test(arguments: fixtureNames())
func resumeOffsetsOnFrameBoundaries(name: String) throws {
    let meta = try JSONDecoder().decode(
        RecordingMeta.self, from: Data(contentsOf: fixturesDir.appending(path: "\(name).meta.json")))
    let length = try Data(contentsOf: fixturesDir.appending(path: "\(name).bin")).count
    var boundaries: Set<Int> = [0]
    var sum = 0
    for n in meta.frames {
        sum += n
        boundaries.insert(sum)
    }
    for offset in meta.resumeOffsets {
        #expect(boundaries.contains(offset), "resume offset \(offset) is not a cumulative sum of frames")
        #expect(offset <= length, "resume offset \(offset) is past the \(length)-byte recording")
    }
}

@Test(arguments: fixtureNames(), Chunking.allCases)
func fixture(name: String, chunking: Chunking) throws {
    let meta = try JSONDecoder().decode(
        RecordingMeta.self, from: Data(contentsOf: fixturesDir.appending(path: "\(name).meta.json")))
    let expected = try JSONDecoder().decode(
        [SummaryItem].self, from: Data(contentsOf: fixturesDir.appending(path: "\(name).expected.json")))
    let data = [UInt8](try Data(contentsOf: fixturesDir.appending(path: "\(name).bin")))
    let nonce = try #require(UInt64(meta.nonce))
    let (events, buffered) = try parseChunks(
        nonce: nonce, data: data, sizes: chunkSizes(chunking, length: data.count, frames: meta.frames))
    #expect(summarize(events) == expected)
    #expect(buffered == 0)
}
