import Foundation
import Testing

@testable import TrikeClient
import TrikeProtocol
@testable import TrikeSession

/// A bytes stream that records what it is asked to do and fails or closes as scripted.
private final class FakeBytesStream: BytesStream, @unchecked Sendable {
    struct Script {
        var openError: (any Error)?
        /// Throws `sendError` on this send (from 0).
        var failingSend: Int?
        var sendError: any Error = ConnectionClosed(code: 0, reason: nil, underlying: "fake drop")
        var finishError: (any Error)?
        /// What `waitForClose` returns.
        var closeCode = 1000
        /// What `closeCode()` returns (the connection has ended); nil: still open.
        var endedCode: Int?
        /// What `receive()` hands out, in order, before nil (downloads).
        var incoming: [Data] = []
        /// Thrown by `receive()` once `incoming` is used up, instead of returning nil.
        var receiveError: (any Error)?
    }

    private let lock = NSLock()
    private let script: Script
    private var log: [String] = []
    private var sends = 0
    private var received = 0

    init(script: Script) { self.script = script }

    var events: [String] { lock.withLock { log } }

    private func note(_ entry: String) { lock.withLock { log.append(entry) } }

    func open(ticket: String) async throws {
        note("open \(ticket)")
        if let error = script.openError { throw error }
    }

    func send(_ data: Data) async throws {
        let index = lock.withLock {
            defer { sends += 1 }
            return sends
        }
        if index == script.failingSend {
            note("send failed")
            throw script.sendError
        }
        note("send \(data.count)")
    }

    func finish() async throws {
        note("finish")
        if let error = script.finishError { throw error }
    }

    func receive() async throws -> Data? {
        let index = lock.withLock {
            defer { received += 1 }
            return received
        }
        if index < script.incoming.count { return script.incoming[index] }
        if let error = script.receiveError {
            note("receive failed")
            throw error
        }
        note("received \(index)")
        return nil
    }

    func closeCode() async -> Int? { script.endedCode }

    func waitForClose(timeout: Duration) async -> Int {
        note("close \(script.closeCode)")
        return script.closeCode
    }

    func cancel() { note("cancel") }
}

/// The streams one upload makes, in order, each with the next script (the last one repeats).
private final class StreamFactory: @unchecked Sendable {
    private let lock = NSLock()
    private let scripts: [FakeBytesStream.Script]
    private var made: [FakeBytesStream] = []

    init(_ scripts: [FakeBytesStream.Script]) { self.scripts = scripts }

    var streams: [FakeBytesStream] { lock.withLock { made } }

    var make: BytesStreamFactory {
        { _ in
            self.lock.withLock {
                let stream = FakeBytesStream(script: self.scripts[min(self.made.count, self.scripts.count - 1)])
                self.made.append(stream)
                return stream
            }
        }
    }
}

/// Every `upload_begin` payload, and every progress report.
private final class Collector: @unchecked Sendable {
    private let lock = NSLock()
    private var payloads: [JSONValue] = []
    private var reports: [UploadProgress] = []

    func add(payload: JSONValue) { lock.withLock { payloads.append(payload) } }
    func add(report: UploadProgress) { lock.withLock { reports.append(report) } }
    var begins: [JSONValue] { lock.withLock { payloads } }
    var progress: [UploadProgress] { lock.withLock { reports } }
}

private let ticket = "AAAAAAAAAAAAAAAAAAAAAA"

/// A file of `size` zero bytes in a fresh temporary directory, as an upload named `name`.
private func item(_ name: String, size: Int) throws -> UploadItem {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("trike-tests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent(name)
    try Data(count: size).write(to: url)
    return try UploadItem.file(url)
}
private let endpoint = try! ServerEndpoint("ws://127.0.0.1:7297")

/// A control connection whose `upload_begin` answers with `ticket`, or throws `beginError`.
private func control(_ collector: Collector, beginError: (any Error)? = nil) -> FakeControl {
    FakeControl(recorder: Recorder()) { method, payload in
        #expect(method == FileTransfer.uploadBegin)
        collector.add(payload: payload)
        if let beginError { throw beginError }
        return ["ticket": .string(ticket), "expires_in_ms": 60000]
    }
}

private func run(
    _ items: [UploadItem], control: FakeControl, factory: StreamFactory, collector: Collector
) async {
    await FileTransfer.upload(
        items, sessionID: "session:s", blockID: "block:b", control: control, endpoint: endpoint,
        makeStream: factory.make, closeTimeout: .seconds(1)
    ) { collector.add(report: $0) }
}

private func isLowercaseUUID(_ text: String) -> Bool {
    UUID(uuidString: text) != nil && text == text.lowercased()
}

private func rexError(_ code: String) -> RexError {
    RexError(method: FileTransfer.uploadBegin, error: ["code": .string(code), "message": "refused"])
}

@Test func singleUploadLeavesOutBatchAndReportsEachChunk() async throws {
    let collector = Collector()
    let factory = StreamFactory([.init()])
    let size = 2 * FileTransfer.chunkSize + 100
    await run(
        [try item("notes.txt", size: size)], control: control(collector), factory: factory,
        collector: collector)

    let begin = try #require(collector.begins.first)
    #expect(collector.begins.count == 1)
    #expect(begin["session_id"]?.stringValue == "session:s")
    #expect(begin["block_id"]?.stringValue == "block:b")
    let args = try #require(begin["args"])
    let ref = try #require(args["ref"]?.stringValue)
    #expect(ref.hasPrefix("upload:"))
    #expect(isLowercaseUUID(String(ref.dropFirst("upload:".count))))
    #expect(args["name"]?.stringValue == "notes.txt")
    #expect(args["size"]?.intValue == size)
    #expect(args["batch"] == nil)
    #expect(args["count"] == nil)
    #expect(args["index"] == nil)

    let total = Int64(size)
    let chunk = Int64(FileTransfer.chunkSize)
    #expect(
        collector.progress == [
            .sending(index: 0, sent: 0, total: total),
            .sending(index: 0, sent: chunk, total: total),
            .sending(index: 0, sent: 2 * chunk, total: total),
            .sending(index: 0, sent: total, total: total),
            .done,
        ])
    #expect(factory.streams.count == 1)
    #expect(
        factory.streams[0].events == [
            "open \(ticket)", "send \(FileTransfer.chunkSize)", "send \(FileTransfer.chunkSize)", "send 100", "finish",
            "close 1000",
        ])
}

@Test func batchSharesOneIDAndCountsTheItems() async throws {
    let collector = Collector()
    let factory = StreamFactory([.init()])
    let items = [
        try item("a.png", size: 10),
        try item("b.txt", size: 0),
        try item("c.bin", size: 20),
    ]
    await run(items, control: control(collector), factory: factory, collector: collector)

    let args = collector.begins.compactMap { $0["args"] }
    #expect(args.count == 3)
    let batch = try #require(args.first?["batch"]?.stringValue)
    #expect(isLowercaseUUID(batch))
    for (index, item) in args.enumerated() {
        #expect(item["batch"]?.stringValue == batch)
        #expect(item["count"]?.intValue == 3)
        #expect(item["index"]?.intValue == index)
        #expect(item["name"]?.stringValue == items[index].name)
        #expect(item["size"]?.intValue == Int(items[index].size))
    }
    #expect(Set(args.compactMap { $0["ref"]?.stringValue }).count == 3)

    #expect(
        collector.progress == [
            .sending(index: 0, sent: 0, total: 10), .sending(index: 0, sent: 10, total: 10),
            .sending(index: 1, sent: 0, total: 0),
            .sending(index: 2, sent: 0, total: 20), .sending(index: 2, sent: 20, total: 20),
            .done,
        ])
    // The empty file still opens, finishes and waits for the close.
    #expect(factory.streams.map(\.events) == [
        ["open \(ticket)", "send 10", "finish", "close 1000"],
        ["open \(ticket)", "finish", "close 1000"],
        ["open \(ticket)", "send 20", "finish", "close 1000"],
    ])
}

@Test func unconfirmedItemLetsTheBatchGoOnAndEndsUnconfirmed() async throws {
    let collector = Collector()
    let factory = StreamFactory([.init(closeCode: 0), .init()])
    let items = [try item("a", size: 5), try item("b", size: 5)]
    await run(items, control: control(collector), factory: factory, collector: collector)

    #expect(collector.progress.last == .unconfirmed(FileTransfer.Reason.notConfirmed))
    #expect(!collector.progress.contains(.done))
    #expect(collector.begins.count == 2)
    #expect(factory.streams.map(\.events).last == ["open \(ticket)", "send 5", "finish", "close 1000"])
}

@Test func laterFailureAfterAnUnconfirmedItemFails() async throws {
    let collector = Collector()
    let factory = StreamFactory([.init(closeCode: 0), .init(failingSend: 0)])
    let items = [try item("a", size: 5), try item("b", size: 5)]
    await run(items, control: control(collector), factory: factory, collector: collector)

    #expect(collector.progress.last == .failed(FileTransfer.Reason.connectionLost))
    #expect(!collector.progress.contains(where: { if case .unconfirmed = $0 { true } else { false } }))
}

@Test func serverClosing1000BeforeOurFinishIsDone() async throws {
    let collector = Collector()
    let closed = ConnectionClosed(code: 1000, reason: nil, underlying: "the bytes stream ended")
    let factory = StreamFactory([.init(finishError: closed, endedCode: 1000)])
    await run([try item("a", size: 5)], control: control(collector), factory: factory, collector: collector)

    #expect(collector.progress == [.sending(index: 0, sent: 0, total: 5), .sending(index: 0, sent: 5, total: 5), .done])
}

@Test func serverClosing1011MidSendFailsWithItsReason() async throws {
    let collector = Collector()
    let closed = ConnectionClosed(code: 1011, reason: "data provider failed", underlying: "the bytes stream ended")
    let factory = StreamFactory([.init(failingSend: 1, sendError: closed, endedCode: 1011)])
    await run(
        [try item("a", size: 3 * FileTransfer.chunkSize)], control: control(collector), factory: factory,
        collector: collector)

    #expect(
        collector.progress.last
            == .failed(FileTransfer.Reason.with(FileTransfer.Reason.endedByMac, "1011 data provider failed")))
    #expect(factory.streams[0].events.suffix(2) == ["send failed", "cancel"])
}

@Test func aFileShorterThanDeclaredFails() async throws {
    let collector = Collector()
    let factory = StreamFactory([.init(endedCode: 0)])
    let real = try item("a", size: 10)
    let short = UploadItem(name: "a", file: real.file, size: 20)
    await run([short], control: control(collector), factory: factory, collector: collector)

    #expect(collector.progress.last == .failed(FileTransfer.Reason.fileChanged))
}

@Test func close1001AfterFinishIsUnconfirmed() async throws {
    let collector = Collector()
    let factory = StreamFactory([.init(), .init(closeCode: 1001)])
    let items = [try item("a", size: 5), try item("b", size: 5)]
    await run(items, control: control(collector), factory: factory, collector: collector)

    guard case .unconfirmed(let reason)? = collector.progress.last else {
        Issue.record("expected unconfirmed, got \(collector.progress)")
        return
    }
    #expect(reason == FileTransfer.Reason.with(FileTransfer.Reason.notConfirmed, "1001"))
    #expect(!collector.progress.contains(.done))
    #expect(factory.streams.map(\.events).last == ["open \(ticket)", "send 5", "finish", "close 1001"])
}

@Test func beginErrorsFailWithReadableReasons() async throws {
    for (code, reason) in [
        ("too_large", FileTransfer.Reason.tooLarge), ("conflict", FileTransfer.Reason.conflict),
    ] {
        let collector = Collector()
        let factory = StreamFactory([.init()])
        await run(
            [try item("big", size: 5)], control: control(collector, beginError: rexError(code)),
            factory: factory, collector: collector)
        #expect(collector.progress == [.sending(index: 0, sent: 0, total: 5), .failed(reason)])
        #expect(factory.streams.isEmpty)
    }
}

@Test func failureBeforeFinishFailsAndCancelsTheStream() async throws {
    let collector = Collector()
    let factory = StreamFactory([.init(failingSend: 1, endedCode: 0)])
    let size = FileTransfer.chunkSize * 3
    await run(
        [try item("a", size: size)], control: control(collector), factory: factory,
        collector: collector)

    #expect(collector.progress.last == .failed(FileTransfer.Reason.connectionLost))
    #expect(
        factory.streams[0].events == ["open \(ticket)", "send \(FileTransfer.chunkSize)", "send failed", "cancel"])

    // A REJECT on the HELLO fails too, before any byte.
    let rejected = Collector()
    let refusing = StreamFactory([.init(openError: DataRejected(code: 0x01), endedCode: 0)])
    await run(
        [try item("a", size: 5)], control: control(rejected), factory: refusing,
        collector: rejected)
    #expect(rejected.progress == [.sending(index: 0, sent: 0, total: 5), .failed(FileTransfer.Reason.rejected)])
    #expect(refusing.streams[0].events == ["open \(ticket)", "cancel"])
}

@Test func cancelledUploadReportsNothingMore() async throws {
    let collector = Collector()
    let factory = StreamFactory([.init()])
    let gate = AsyncStream<Void>.makeStream()
    let control = FakeControl(recorder: Recorder()) { _, _ in
        for await _ in gate.stream {}  // never answers until cancelled
        throw CancellationError()
    }
    let upload = try item("a", size: 5)
    let task = Task {
        await run([upload], control: control, factory: factory, collector: collector)
    }
    try await Task.sleep(for: .milliseconds(50))
    task.cancel()
    gate.continuation.finish()
    await task.value
    #expect(collector.progress == [.sending(index: 0, sent: 0, total: 5)])
    #expect(factory.streams.isEmpty)
}

// MARK: - list, pwd, downloads

/// A control connection that answers `method` with `result`, recording each payload.
private func answering(_ method: String, _ result: JSONValue, collector: Collector) -> FakeControl {
    FakeControl(recorder: Recorder()) { asked, payload in
        #expect(asked == method)
        collector.add(payload: payload)
        return result
    }
}

@Test func listAsksForFilesAndSortsDirectoriesFirst() async throws {
    let collector = Collector()
    let result: JSONValue = [
        "path": "/Users/me/Projects", "home": "/Users/me", "status": "ok", "truncated": true,
        "entries": [
            ["name": "zeta.txt", "file": true],
            ["name": "b", "file": false],
            ["name": "A10"],
            ["name": ".git"],
            ["name": "a2", "symlink": true],
            ["name": "file10.md", "file": true],
            ["name": "file2.md", "file": true],
            ["name": ".env", "file": true],
            ["name": "link.txt", "file": true, "symlink": true],
        ],
    ]
    let listing = try await FileTransfer.list(
        path: "/Users/me/Projects", sessionID: "session:s", blockID: "block:b",
        control: answering(FileTransfer.listDir, result, collector: collector))

    let args = try #require(collector.begins.first?["args"])
    #expect(args == ["path": "/Users/me/Projects", "files": true, "limit": .int(2000)])
    #expect(collector.begins.first?["block_id"]?.stringValue == "block:b")
    #expect(listing.path == "/Users/me/Projects")
    #expect(listing.home == "/Users/me")
    #expect(listing.isOK)
    #expect(listing.truncated)
    #expect(listing.entries.map(\.name) == [".git", "a2", "A10", "b", ".env", "file2.md", "file10.md", "link.txt", "zeta.txt"])
    #expect(listing.entries.map(\.isDirectory) == [true, true, true, true, false, false, false, false, false])
    #expect(listing.entries.filter(\.isSymlink).map(\.name) == ["a2", "link.txt"])

    // No path: the Mac's default; a refused listing keeps its status.
    let denied = Collector()
    let refused = try await FileTransfer.list(
        path: nil, sessionID: "session:s", blockID: "block:b",
        control: answering(
            FileTransfer.listDir, ["path": "/private", "home": "/Users/me", "status": "denied", "entries": []],
            collector: denied))
    #expect(denied.begins.first?["args"] == ["files": true, "limit": .int(2000)])
    #expect(refused.status == "denied")
    #expect(!refused.isOK)
    #expect(refused.entries.isEmpty)
    #expect(!refused.truncated)
}

@Test func pwdPathTakesTheFileURLsPath() {
    #expect(FileTransfer.pwdPath(["pwd": "file://mac.local/Users/me/a%20b", "owner": "x"]) == "/Users/me/a b")
    #expect(FileTransfer.pwdPath(["pwd": "file:///tmp/%E6%96%87%E4%BB%B6"]) == "/tmp/文件")  // no host
    #expect(FileTransfer.pwdPath(["pwd": "FILE://host/"]) == "/")
    #expect(FileTransfer.pwdPath("file://host/srv/app?x=1") == "/srv/app")
    #expect(FileTransfer.pwdPath(["pwd": "/plain/path"]) == "/plain/path")
    #expect(FileTransfer.pwdPath(["pwd": "https://example.com/a"]) == nil)
    #expect(FileTransfer.pwdPath(["pwd": "file://host"]) == nil)
    #expect(FileTransfer.pwdPath(["pwd": ""]) == nil)
    #expect(FileTransfer.pwdPath(["owner": "x"]) == nil)
}

@Test func beginDownloadSendsTheVersionAndNotModifiedHasNoTicket() async throws {
    let collector = Collector()
    let (info, unchangedTicket) = try await FileTransfer.beginDownload(
        path: "/Users/me/a.png", ifNoneMatch: "v1", sessionID: "session:s", blockID: "block:b",
        control: answering(
            FileTransfer.downloadBegin,
            ["not_modified": true, "path": "/Users/me/a.png", "name": "a.png", "size": 12],
            collector: collector))
    #expect(unchangedTicket == nil)
    #expect(info.notModified)
    #expect(info.version == "v1")
    #expect(info.name == "a.png")
    #expect(info.size == 12)
    let args = try #require(collector.begins.first?["args"])
    let ref = try #require(args["ref"]?.stringValue)
    #expect(ref.hasPrefix("download:"))
    #expect(isLowercaseUUID(String(ref.dropFirst("download:".count))))
    #expect(args["path"]?.stringValue == "/Users/me/a.png")
    #expect(args["if_none_match"]?.stringValue == "v1")

    let fresh = Collector()
    let (full, freshTicket) = try await FileTransfer.beginDownload(
        path: "~/b.pdf", ifNoneMatch: nil, sessionID: "session:s", blockID: "block:b",
        control: answering(
            FileTransfer.downloadBegin,
            [
                "ticket": .string(ticket), "expires_in_ms": 60000, "path": "/Users/me/b.pdf", "name": "b.pdf",
                "size": 3_000_000_000, "modified_at": "2026-12-13T09:00:00Z", "version": "v2",
            ],
            collector: fresh))
    #expect(freshTicket == ticket)
    #expect(!full.notModified)
    #expect(full.version == "v2")
    #expect(full.path == "/Users/me/b.pdf")
    #expect(full.size == 3_000_000_000)
    #expect(full.expiresIn == .seconds(60))
    #expect(info.expiresIn == .seconds(60))  // not given: Rex's 60 s
    #expect(fresh.begins.first?["args"]?["if_none_match"] == nil)
}

/// A fresh directory for one download test.
private func downloadDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("trike-dl-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

private func contents(of directory: URL) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
}

/// Every (received, size) report.
private final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var reports: [[Int64]] = []
    func add(_ received: Int64, _ size: Int64) { lock.withLock { reports.append([received, size]) } }
    var all: [[Int64]] { lock.withLock { reports } }
}

private func download(
    size: Int64, to destination: URL, factory: StreamFactory, log: ProgressLog = ProgressLog()
) async throws {
    try await FileTransfer.stream(
        ticket: ticket, size: size, to: destination, endpoint: endpoint, makeStream: factory.make,
        closeTimeout: .seconds(1)
    ) { log.add($0, $1) }
}

@Test func streamWritesTheWholeFileAfterClose1000() async throws {
    let directory = try downloadDirectory()
    let destination = directory.appendingPathComponent("hello.txt")
    let factory = StreamFactory([.init(incoming: [Data("hel".utf8), Data("lo".utf8)])])
    let log = ProgressLog()
    try await download(size: 5, to: destination, factory: factory, log: log)

    #expect(try String(contentsOf: destination, encoding: .utf8) == "hello")
    #expect(contents(of: directory) == ["hello.txt"])
    #expect(log.all == [[0, 5], [3, 5], [5, 5]])
    // Our direction is finished at once; nothing is sent.
    #expect(factory.streams[0].events == ["open \(ticket)", "finish", "received 2", "close 1000"])

    // An empty file, and a newer copy that replaces the old one.
    let empty = directory.appendingPathComponent("empty")
    try await download(size: 0, to: empty, factory: StreamFactory([.init()]))
    #expect(try Data(contentsOf: empty).isEmpty)
    try await download(size: 3, to: destination, factory: StreamFactory([.init(incoming: [Data("new".utf8)])]))
    #expect(try String(contentsOf: destination, encoding: .utf8) == "new")
    #expect(contents(of: directory) == ["empty", "hello.txt"])
}

@Test func streamNeedsClose1000AndTheFullSize() async throws {
    struct Case {
        let script: FakeBytesStream.Script
        let size: Int64
        let reason: String
    }
    let closedEarly = ConnectionClosed(code: 1011, reason: "data provider failed", underlying: "the bytes stream ended")
    let cases = [
        // Short: the Mac closed with 1000 after 3 of 5 bytes.
        Case(script: .init(incoming: [Data("abc".utf8)]), size: 5,
             reason: FileTransfer.Reason.with(FileTransfer.Reason.incomplete, "3 / 5")),
        // Every byte, but not 1000.
        Case(script: .init(closeCode: 1001, incoming: [Data("abcde".utf8)]), size: 5,
             reason: FileTransfer.Reason.with(FileTransfer.Reason.endedByMac, "1001")),
        // Every byte, and no close frame.
        Case(script: .init(closeCode: 0, incoming: [Data("abcde".utf8)]), size: 5,
             reason: FileTransfer.Reason.connectionLost),
        // More than announced.
        Case(script: .init(incoming: [Data("abc".utf8), Data("def".utf8)]), size: 5,
             reason: FileTransfer.Reason.with(FileTransfer.Reason.incomplete, "6 > 5")),
        // The connection broke mid-stream.
        Case(script: .init(incoming: [Data("ab".utf8)], receiveError: closedEarly), size: 5,
             reason: FileTransfer.downloadReason(for: closedEarly)),
    ]
    for item in cases {
        let directory = try downloadDirectory()
        let destination = directory.appendingPathComponent("a.bin")
        try Data("old".utf8).write(to: destination)
        let factory = StreamFactory([item.script])
        do {
            try await download(size: item.size, to: destination, factory: factory)
            Issue.record("expected a failure for \(item.reason)")
        } catch {
            #expect(FileTransfer.downloadReason(for: error) == item.reason)
        }
        // The old copy stays as it was, and nothing partial is left beside it.
        #expect(try String(contentsOf: destination, encoding: .utf8) == "old")
        #expect(contents(of: directory) == ["a.bin"])
        #expect(factory.streams[0].events.last == "cancel")
    }
    #expect(
        FileTransfer.downloadReason(for: closedEarly)
            == FileTransfer.Reason.with(FileTransfer.Reason.endedByMac, "1011 data provider failed"))
}

@Test func streamCountsTheMacsEarlyCloseAfterEverything() async throws {
    // The Mac sent everything and closed with 1000 before our end went out.
    let directory = try downloadDirectory()
    let destination = directory.appendingPathComponent("a.txt")
    let closed = ConnectionClosed(code: 1000, reason: nil, underlying: "the bytes stream ended")
    let factory = StreamFactory([.init(finishError: closed, endedCode: 1000, incoming: [Data("hi".utf8)])])
    try await download(size: 2, to: destination, factory: factory)
    #expect(try String(contentsOf: destination, encoding: .utf8) == "hi")

    // A REJECT on the HELLO: nothing is written.
    let refused = StreamFactory([.init(openError: DataRejected(code: 0x01))])
    let other = directory.appendingPathComponent("b.txt")
    await #expect(throws: DataRejected.self) { try await download(size: 2, to: other, factory: refused) }
    #expect(contents(of: directory) == ["a.txt"])
}

@Test func downloadReasonsForBeginErrors() {
    func rex(_ code: String) -> RexError {
        RexError(method: FileTransfer.downloadBegin, error: ["code": .string(code), "message": "no such file"])
    }
    #expect(FileTransfer.downloadReason(for: rex("conflict")) == FileTransfer.Reason.downloadConflict)
    #expect(FileTransfer.downloadReason(for: rex("bad_request")) == FileTransfer.Reason.notAFile)
    #expect(FileTransfer.downloadReason(for: rex("not_found")) == "no such file")
    #expect(FileTransfer.downloadReason(for: DownloadFailed(FileTransfer.Reason.writeFailed)) == FileTransfer.Reason.writeFailed)
}
