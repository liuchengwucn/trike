import Foundation
import Testing
import TrikeProtocol

@testable import TrikeClient
@testable import TrikeSession

/// A seed served in pages like Rex with `max_bytes`: `terminal.format` answers with the first page
/// and a result id (no id and no `eof` for a single page, as an older server would), `blob_read`
/// with the page that starts at `offset` (in UTF-8 bytes).
final class SeedPages: @unchecked Sendable {
    static let resultID = 7

    struct Read: Equatable {
        let id: Int
        let offset: Int
        let maxBytes: Int
    }

    let pages: [String]
    private let lock = NSLock()
    private var formats: [Int?] = []
    private var reads: [Read] = []
    private var failures: [Int: any Error] = [:]

    init(_ pages: [String]) { self.pages = pages }

    /// `max_bytes` of every `terminal.format` request.
    var formatMaxBytes: [Int?] { lock.withLock { formats } }
    var blobReads: [Read] { lock.withLock { reads } }
    var total: Int { pages.reduce(0) { $0 + $1.utf8.count } }

    /// The `n`th `blob_read` (1-based, counted across fetches) throws `error`.
    func failRead(_ n: Int, with error: any Error) { lock.withLock { failures[n] = error } }

    func format(_ payload: JSONValue) -> JSONValue {
        lock.withLock { formats.append(payload["args"]?["max_bytes"]?.intValue) }
        guard pages.count > 1 else { return ["content": .string(pages[0])] }
        return ["content": .string(pages[0]), "id": .int(Self.resultID), "eof": false, "total": .int(total)]
    }

    func blobRead(_ payload: JSONValue) throws -> JSONValue {
        let args = payload["args"]
        let read = Read(
            id: args?["id"]?.intValue ?? -1, offset: args?["offset"]?.intValue ?? -1,
            maxBytes: args?["max_bytes"]?.intValue ?? -1)
        let failure: (any Error)? = lock.withLock {
            reads.append(read)
            return failures.removeValue(forKey: reads.count)
        }
        if let failure { throw failure }
        var start = 0
        for (index, page) in pages.enumerated() {
            if index > 0, start == read.offset {
                return [
                    "id": .int(Self.resultID), "data": .string(page), "total": .int(total),
                    "eof": .bool(index == pages.count - 1),
                ]
            }
            start += page.utf8.count
        }
        throw ScriptedFailure()  // no page starts at that offset
    }
}

private func rex(_ code: String) -> RexError {
    RexError(method: "com.superlogical.terminal.blob_read", error: ["code": .string(code), "message": "x"])
}

private let pageBytes = BlockSession.seedPageBytes

@MainActor
@Test func aLongSeedIsReadInPagesAtCumulativeByteOffsetsAndShownOnce() async throws {
    let pages = SeedPages(["AAAA", "é€-", "ZZ"])  // the middle page is 3 characters, 6 bytes
    let h = Harness(seedPages: pages)
    _ = try #require(await h.goLive())
    #expect(h.renderer.screens == [Array("AAAAé€-ZZ".utf8)])
    #expect(pages.formatMaxBytes == [pageBytes])
    #expect(
        pages.blobReads == [
            .init(id: SeedPages.resultID, offset: 4, maxBytes: pageBytes),
            .init(id: SeedPages.resultID, offset: 10, maxBytes: pageBytes),
        ])
    let seeding = h.recorder.entries.filter { $0.hasPrefix("com.superlogical.terminal.") && !$0.hasSuffix(".size") }
    #expect(
        seeding == [
            "com.superlogical.terminal.format", "com.superlogical.terminal.blob_read",
            "com.superlogical.terminal.blob_read",
        ])
}

@MainActor
@Test func aSeedInOneReplyWithoutAnIDNeedsNoBlobRead() async throws {
    let pages = SeedPages(["ONLY"])
    let h = Harness(seedPages: pages)
    _ = try #require(await h.goLive())
    #expect(h.renderer.screens == [Array("ONLY".utf8)])
    #expect(pages.formatMaxBytes == [pageBytes])
    #expect(pages.blobReads.isEmpty)
    #expect(!h.recorder.entries.contains("com.superlogical.terminal.blob_read"))
}

@MainActor
@Test func aFailedPageIsHandledLikeAFailedSeed() async throws {
    let pages = SeedPages(["AAAA", "BB", "CC"])
    pages.failRead(2, with: ScriptedFailure())  // after one page went through
    let h = Harness(seedPages: pages)
    h.session.open()
    h.renderer.layout(GridSize(columns: 50, rows: 20))
    #expect(await eventually { await h.data.streams.count == 1 })
    await h.data.last?.push(snapshotAndResize)
    #expect(await eventually { h.session.state == .disconnected(reason: "scripted failure", retrying: false) })
    #expect(h.recorder.entries.contains("data.close"))
    #expect(await h.controls.disconnects == 0)
    #expect(h.renderer.screens.isEmpty)

    h.session.reconnect()  // the retry button
    _ = try #require(await h.goLiveAgain(streams: 2))
    #expect(h.renderer.screens == [Array("AAAABBCC".utf8)])
    #expect(await h.controls.connects == 1)
}

@MainActor
@Test func anExpiredSeedResultIsFetchedAgainOnce() async throws {
    let pages = SeedPages(["AAAA", "BB", "CC"])
    pages.failRead(2, with: rex("not_found"))
    let h = Harness(seedPages: pages)
    _ = try #require(await h.goLive())
    #expect(h.renderer.screens == [Array("AAAABBCC".utf8)])
    #expect(pages.formatMaxBytes.count == 2)
    #expect(pages.blobReads.map(\.offset) == [4, 6, 4, 6])
}

@MainActor
@Test func aSeedResultThatExpiresTwiceIsRetriedNotTakenForAClosedBlock() async throws {
    let pages = SeedPages(["AAAA", "BB", "CC"])
    pages.failRead(1, with: rex("not_found"))
    pages.failRead(2, with: rex("not_found"))
    #expect(BlockSession.classify(SeedExpired(underlying: rex("not_found"))) == .connection)
    let h = Harness(seedPages: pages)
    h.session.open()
    h.renderer.layout(GridSize(columns: 50, rows: 20))
    #expect(await eventually { await h.data.streams.count == 1 })
    await h.data.last?.push(snapshotAndResize)
    // Retried from the start (a new stream), and the third fetch goes through.
    _ = try #require(await h.goLiveAgain(streams: 2))
    #expect(h.renderer.screens == [Array("AAAABBCC".utf8)])
    #expect(pages.formatMaxBytes.count == 3)
    #expect(await h.controls.connects == 1)
}
