import Foundation
import TrikeClient
import TrikeProtocol

/// One file to upload: a local file, read a chunk at a time while it is sent (never whole into
/// memory). `size` is what `upload_begin` declares; the file must still hold that many bytes.
public struct UploadItem: Sendable {
    public let name: String
    public let file: URL
    public let size: Int64

    public init(name: String, file: URL, size: Int64) {
        self.name = name
        self.file = file
        self.size = size
    }

    /// `file` under `name` (its own name if nil), with the size the file system reports.
    public static func file(_ file: URL, name: String? = nil) throws -> UploadItem {
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        return UploadItem(name: name ?? file.lastPathComponent, file: file, size: size)
    }
}

/// How an upload is going. `.sending` counts the bytes of item `index` (from 0): `sent` of its
/// `total`.
public enum UploadProgress: Sendable, Equatable {
    case sending(index: Int, sent: Int64, total: Int64)
    case done
    /// The bytes all went out and our direction was finished, but no close with 1000 came for at
    /// least one item: the files may well have arrived.
    case unconfirmed(String)
    case failed(String)
}

/// One bytes.v1 stream as `FileTransfer` uses it (`BytesClient` conforms; tests use fakes).
public protocol BytesStream: Sendable {
    func open(ticket: String) async throws
    func send(_ data: Data) async throws
    func finish() async throws
    /// The peer's next message; nil after its empty message or once the connection has ended.
    func receive() async throws -> Data?
    func waitForClose(timeout: Duration) async -> Int
    /// The server's close code once the connection has ended (0: no close frame); nil while open.
    func closeCode() async -> Int?
    func cancel()
}

extension BytesClient: BytesStream {}

/// Makes the stream for one item's ticket.
public typealias BytesStreamFactory = @Sendable (ServerEndpoint) -> any BytesStream

public enum FileTransfer {
    /// Bytes per binary message: 64 KiB. Rex's API document (`GET /llms.txt`, revision 31),
    /// "Message Size": every server allows at least 65,536 bytes; and "Data Connections": the
    /// server's own data messages hold 1 to 65,536 bytes. Rex 1.0.1 closes a data
    /// connection with 1009 on a 256 KiB message, though its control connection takes 1 MiB.
    public static let chunkSize = 64 * 1024
    /// How long to wait for the server's close after our direction is finished.
    public static let closeTimeout: Duration = .seconds(30)
    /// How long a stream that failed while sending gets to report its close code.
    static let failureCloseWait: Duration = .seconds(2)
    public static let uploadBegin = "com.superlogical.terminal.upload_begin"

    /// The readable reasons `.failed` and `.unconfirmed` carry for the cases the app explains.
    /// English keys: the app localizes them (other reasons are the error's own words). A reason
    /// can carry a detail after the key, as `"<key> (<detail>)"`.
    public enum Reason {
        /// `too_large`: Rex refused the file (too big, or too little room on the Mac's disk).
        public static let tooLarge = "The Mac refused the file: too large or not enough space"
        /// `conflict`: too many uploads waiting on the Mac.
        public static let conflict = "Too many uploads at once. Try again in a moment."
        /// The data connection was refused (a stale or used ticket, the block gone).
        public static let rejected = "The Mac refused the data connection"
        /// The control or data connection failed.
        public static let connectionLost = "The connection was lost"
        /// The server closed the data connection with a code other than 1000 (detail: code, reason).
        public static let endedByMac = "The Mac ended the transfer"
        /// The control request got no answer in time.
        public static let timedOut = "The Mac didn't answer in time"
        /// The local file no longer holds the bytes it had when it was picked.
        public static let fileChanged = "The file changed before it was sent"
        /// `.unconfirmed`: everything was sent, but the Mac never confirmed it.
        public static let notConfirmed = "The Mac didn't confirm the file"
        /// `conflict` on `download_begin`: too many downloads waiting on the Mac.
        public static let downloadConflict = "Too many downloads at once. Try again in a moment."
        /// `bad_request` on `download_begin`: not a regular file (a directory, a device).
        public static let notAFile = "This isn't a file that can be downloaded"
        /// The download ended with fewer (or more) bytes than the Mac announced (detail: counts).
        public static let incomplete = "The download was incomplete"
        /// The downloaded bytes could not be written on this device.
        public static let writeFailed = "Couldn't save the file on this device"

        /// `key` with a detail: "<key> (<detail>)".
        public static func with(_ key: String, _ detail: String) -> String { "\(key) (\(detail))" }
    }

    /// Uploads a batch to the block's machine; the terminal types the paths once all have arrived.
    /// Items go one after another, each on its own ticket and stream. Single-item uploads leave
    /// out `batch`, `count` and `index`.
    ///
    /// An item fails (and the batch stops) if anything goes wrong before all its bytes are sent,
    /// unless the server then closes with 1000 (it had everything). An item whose bytes all went
    /// out but which never saw the 1000 is unconfirmed: the batch goes on (it most likely
    /// arrived), and ends `.unconfirmed` unless a later item fails. A cancelled task cancels the
    /// stream in flight and reports nothing more.
    public static func upload(
        _ items: [UploadItem], sessionID: String, blockID: String,
        control: any ControlTransport, endpoint: ServerEndpoint,
        progress: @Sendable (UploadProgress) -> Void
    ) async {
        await upload(
            items, sessionID: sessionID, blockID: blockID, control: control, endpoint: endpoint,
            makeStream: { BytesClient(endpoint: $0) }, closeTimeout: closeTimeout, progress: progress)
    }

    /// `upload` with the streams and the close wait given (tests).
    static func upload(
        _ items: [UploadItem], sessionID: String, blockID: String,
        control: any ControlTransport, endpoint: ServerEndpoint,
        makeStream: BytesStreamFactory, closeTimeout: Duration,
        progress: @Sendable (UploadProgress) -> Void
    ) async {
        let batch = items.count > 1 ? UUID().uuidString.lowercased() : nil
        // Never the names: counts and sizes only.
        TrikeLog.log(
            "transfer",
            "upload of \(items.count) file(s), \(items.reduce(Int64(0)) { $0 + $1.size }) bytes, into \(TrikeLog.short(blockID))")
        var unconfirmed: String?
        for (index, item) in items.enumerated() {
            let outcome = await send(
                item, index: index, count: items.count, batch: batch, sessionID: sessionID, blockID: blockID,
                control: control, endpoint: endpoint, makeStream: makeStream, closeTimeout: closeTimeout,
                progress: progress)
            switch outcome {
            case .cancelled:
                TrikeLog.log("transfer", "upload cancelled at item \(index + 1)/\(items.count)")
                return
            case .failed(let reason):
                progress(.failed(reason))
                return
            case .unconfirmed(let reason):
                if unconfirmed == nil { unconfirmed = reason }
            case .done:
                break
            }
        }
        TrikeLog.log("transfer", unconfirmed == nil ? "upload done" : "upload sent, not confirmed by the Mac")
        progress(unconfirmed.map(UploadProgress.unconfirmed) ?? .done)
    }

    private enum ItemOutcome {
        case done, unconfirmed(String), failed(String), cancelled
    }

    private static func send(
        _ item: UploadItem, index: Int, count: Int, batch: String?, sessionID: String, blockID: String,
        control: any ControlTransport, endpoint: ServerEndpoint, makeStream: BytesStreamFactory,
        closeTimeout: Duration, progress: @Sendable (UploadProgress) -> Void
    ) async -> ItemOutcome {
        let total = item.size
        progress(.sending(index: index, sent: 0, total: total))
        var args: [String: JSONValue] = [
            "ref": .string("upload:\(UUID().uuidString.lowercased())"),
            "name": .string(item.name),
            "size": .number(Double(item.size)),
        ]
        if let batch {
            args["batch"] = .string(batch)
            args["count"] = .int(count)
            args["index"] = .int(index)
        }
        var opened: (any BytesStream)?
        var sent: Int64 = 0
        do {
            let file = try FileHandle(forReadingFrom: item.file)
            defer { try? file.close() }
            let result = try await control.blockRequest(
                sessionID: sessionID, blockID: blockID, method: uploadBegin, args: .object(args))
            guard let ticket = result["ticket"]?.stringValue else {
                throw ProtocolViolation("upload_begin returned no ticket")
            }
            try Task.checkCancellation()
            let stream = makeStream(endpoint)
            opened = stream
            try await stream.open(ticket: ticket)
            while sent < total {
                try Task.checkCancellation()
                let want = Int(min(Int64(chunkSize), total - sent))
                guard let chunk = try file.read(upToCount: want), chunk.count == want else {
                    throw FileChanged()
                }
                try await stream.send(chunk)
                sent += Int64(chunk.count)
                progress(.sending(index: index, sent: sent, total: total))
            }
            try Task.checkCancellation()
            try await stream.finish()
        } catch {
            if Task.isCancelled || error is CancellationError {
                opened?.cancel()
                return .cancelled
            }
            guard let stream = opened else {
                TrikeLog.log("transfer", "upload item \(index + 1)/\(count) failed before streaming: \(TrikeLog.describe(error))")
                return .failed(reason(for: error))
            }
            // The server may have closed first: with 1000 once it had every byte (then the item
            // arrived), with another code when it gave up (its code says why).
            var code = await stream.closeCode()
            if code == nil { code = await stream.waitForClose(timeout: failureCloseWait) }
            stream.cancel()
            if Task.isCancelled { return .cancelled }
            TrikeLog.log(
                "transfer",
                "upload item \(index + 1)/\(count) stream ended at \(sent)/\(total) bytes: \(TrikeLog.describe(error)), close code \(code ?? 0)")
            if code == 1000, sent == total, !(error is FileChanged) { return .done }
            if let closed = error as? ConnectionClosed, closed.code != 0 { return .failed(reason(for: closed)) }
            if let code, code != 0, code != 1000 { return .failed(Reason.with(Reason.endedByMac, "\(code)")) }
            return .failed(reason(for: error))
        }
        let code = await opened?.waitForClose(timeout: closeTimeout) ?? 0
        if Task.isCancelled { return .cancelled }
        TrikeLog.detail("transfer", "upload item \(index + 1)/\(count) sent \(total) bytes, close code \(code)")
        if code == 1000 { return .done }
        return .unconfirmed(code == 0 ? Reason.notConfirmed : Reason.with(Reason.notConfirmed, "\(code)"))
    }

    private struct FileChanged: Error {}

    /// A readable reason for an upload that failed before its bytes were all sent.
    static func reason(for error: any Error) -> String {
        switch error {
        case let rex as RexError:
            switch rex.code {
            case "too_large": return Reason.tooLarge
            case "conflict": return Reason.conflict
            default: return rex.message.isEmpty ? rex.code : rex.message
            }
        case is DataRejected: return Reason.rejected
        case let closed as ConnectionClosed:
            guard closed.code != 0, closed.code != 1000 else { return Reason.connectionLost }
            let detail = [String(closed.code), closed.reason].compactMap { $0 }.filter { !$0.isEmpty }
            return Reason.with(Reason.endedByMac, detail.joined(separator: " "))
        case is RequestTimedOut: return Reason.timedOut
        case is FileChanged, is CocoaError: return Reason.fileChanged
        default: return String(describing: error)
        }
    }
}

// MARK: - Browsing and downloads

/// One entry of a directory listing. Rex follows symlinks: a link to a file is a file (`file:
/// true`), a link to a folder a folder, and a dangling link is not listed (verified on Rex 1.0.1).
public struct DirEntry: Sendable, Hashable {
    public let name: String
    public let isDirectory: Bool
    public let isSymlink: Bool

    public init(name: String, isDirectory: Bool, isSymlink: Bool) {
        self.name = name
        self.isDirectory = isDirectory
        self.isSymlink = isSymlink
    }
}

/// A `terminal.list_dir` result: `path` as the Mac resolved it, the user's `home`, `status`
/// (`ok`, `missing`, `not_dir`, `denied`), the entries (directories first, then files, each by
/// name as Finder sorts) and whether the Mac cut the list at its limit.
public struct DirListing: Sendable {
    public let path: String
    public let home: String
    public let status: String
    public let entries: [DirEntry]
    public let truncated: Bool

    public init(path: String, home: String, status: String, entries: [DirEntry], truncated: Bool) {
        self.path = path
        self.home = home
        self.status = status
        self.entries = entries
        self.truncated = truncated
    }

    public var isOK: Bool { status == "ok" }
}

/// What `download_begin` says about a file. `version` is the Mac's tag for this content (the next
/// request's `if_none_match`); `notModified`: the copy with that tag is still current, and nothing
/// is sent. `expiresIn`: how long the ticket stays valid (`expires_in_ms`, 60 s when not given).
public struct DownloadInfo: Sendable {
    public let name: String
    public let size: Int64
    public let version: String?
    public let notModified: Bool
    public let path: String
    public let expiresIn: Duration

    public init(
        name: String, size: Int64, version: String?, notModified: Bool, path: String,
        expiresIn: Duration = .seconds(60)
    ) {
        self.name = name
        self.size = size
        self.version = version
        self.notModified = notModified
        self.path = path
        self.expiresIn = expiresIn
    }
}

/// A download that did not complete, with a `FileTransfer.Reason` (and a detail).
public struct DownloadFailed: Error, CustomStringConvertible, Sendable, LogDescribable {
    public let reason: String
    public init(_ reason: String) { self.reason = reason }
    public var description: String { reason }
    /// The reason is one of `FileTransfer.Reason`'s fixed phrases with counts or a close code.
    public var logDescription: String { reason }
}

extension FileTransfer {
    public static let listDir = "com.superlogical.terminal.list_dir"
    public static let downloadBegin = "com.superlogical.terminal.download_begin"
    public static let pwd = "com.superlogical.terminal.pwd"
    /// The most entries one listing asks for (Rex's own default).
    public static let listLimit = 2000

    /// Lists `path` (nil: the Mac's default, the terminal's working directory) with its files.
    public static func list(path: String?, sessionID: String, blockID: String, control: any ControlTransport)
        async throws -> DirListing
    {
        try await list(path: path, files: true, limit: listLimit, sessionID: sessionID, blockID: blockID, control: control)
    }

    /// `list` with the files left out or not, and at most `limit` entries (a tapped path's check
    /// asks for none of them: `files: false, limit: 1`).
    public static func list(
        path: String?, files: Bool, limit: Int, sessionID: String, blockID: String, control: any ControlTransport
    ) async throws -> DirListing {
        var args: [String: JSONValue] = ["files": .bool(files), "limit": .int(limit)]
        if let path { args["path"] = .string(path) }
        let result = try await control.blockRequest(
            sessionID: sessionID, blockID: blockID, method: listDir, args: .object(args))
        return listing(from: result, asked: path)
    }

    /// A `list_dir` result as a listing: an entry is a file when `file` is true, else a directory.
    static func listing(from result: JSONValue, asked: String?) -> DirListing {
        var directories: [DirEntry] = []
        var files: [DirEntry] = []
        for entry in result["entries"]?.arrayValue ?? [] {
            guard let name = entry["name"]?.stringValue, !name.isEmpty, name != ".", name != ".." else { continue }
            let file = entry["file"]?.boolValue ?? false
            let item = DirEntry(name: name, isDirectory: !file, isSymlink: entry["symlink"]?.boolValue ?? false)
            if file { files.append(item) } else { directories.append(item) }
        }
        let byName: (DirEntry, DirEntry) -> Bool = { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return DirListing(
            path: result["path"]?.stringValue ?? asked ?? "/",
            home: result["home"]?.stringValue ?? "",
            status: result["status"]?.stringValue ?? "ok",
            entries: directories.sorted(by: byName) + files.sorted(by: byName),
            truncated: result["truncated"]?.boolValue ?? false)
    }

    /// Phase 1: `download_begin {ref: "download:<uuid>", path, if_none_match}`. The ticket is nil
    /// when the Mac answers `not_modified` (nothing to stream). The caller can look at `info.size`
    /// before streaming (the ticket stays valid for `expires_in_ms`, 60 s).
    public static func beginDownload(
        path: String, ifNoneMatch: String?, sessionID: String, blockID: String, control: any ControlTransport
    ) async throws -> (info: DownloadInfo, ticket: String?) {
        var args: [String: JSONValue] = [
            "ref": .string("download:\(UUID().uuidString.lowercased())"),
            "path": .string(path),
        ]
        if let ifNoneMatch { args["if_none_match"] = .string(ifNoneMatch) }
        let result = try await control.blockRequest(
            sessionID: sessionID, blockID: blockID, method: downloadBegin, args: .object(args))
        let notModified = result["not_modified"]?.boolValue ?? false
        let resolved = result["path"]?.stringValue ?? path
        let size: Int64 =
            if case .number(let number)? = result["size"], number >= 0, number < 9e15 { Int64(number) } else { 0 }
        let info = DownloadInfo(
            name: result["name"]?.stringValue ?? (resolved as NSString).lastPathComponent,
            size: size,
            // Not modified: the version asked about is the current one, whether or not it is repeated.
            version: result["version"]?.stringValue ?? (notModified ? ifNoneMatch : nil),
            notModified: notModified, path: resolved,
            expiresIn: result["expires_in_ms"]?.intValue.flatMap { $0 > 0 ? .milliseconds($0) : nil } ?? .seconds(60))
        if notModified {
            TrikeLog.log("transfer", "download not modified since the cached copy")
            return (info, nil)
        }
        guard let ticket = result["ticket"]?.stringValue, !ticket.isEmpty else {
            throw ProtocolViolation("download_begin returned no ticket")
        }
        return (info, ticket)
    }

    /// Phase 2: opens the bytes stream on `ticket`, finishes our direction at once, and writes what
    /// arrives into a temporary file beside `destination`. Only a stream that closes with 1000
    /// after exactly `size` bytes is moved into `destination` (atomically, replacing it); anything
    /// else throws (`DownloadFailed`, the stream's error, or `CancellationError`) and leaves
    /// `destination` as it was. `progress` gets (received, size) after every message.
    public static func stream(
        ticket: String, size: Int64, to destination: URL, endpoint: ServerEndpoint,
        progress: @Sendable (Int64, Int64) -> Void
    ) async throws {
        try await stream(
            ticket: ticket, size: size, to: destination, endpoint: endpoint,
            makeStream: { BytesClient(endpoint: $0) }, closeTimeout: closeTimeout, progress: progress)
    }

    /// `stream` with the stream and the close wait given (tests).
    static func stream(
        ticket: String, size: Int64, to destination: URL, endpoint: ServerEndpoint,
        makeStream: BytesStreamFactory, closeTimeout: Duration,
        progress: @Sendable (Int64, Int64) -> Void
    ) async throws {
        let files = FileManager.default
        let directory = destination.deletingLastPathComponent()
        let temporary = directory.appendingPathComponent(".\(UUID().uuidString).download")
        let handle: FileHandle
        do {
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
            guard files.createFile(atPath: temporary.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
            handle = try FileHandle(forWritingTo: temporary)
        } catch {
            throw DownloadFailed(Reason.writeFailed)
        }
        var handleOpen = true
        var moved = false
        defer {
            if handleOpen { try? handle.close() }
            if !moved { try? files.removeItem(at: temporary) }
        }
        let stream = makeStream(endpoint)
        do {
            try Task.checkCancellation()
            try await stream.open(ticket: ticket)
            do {
                try await stream.finish()
            } catch let closed as ConnectionClosed {
                // The Mac may have sent everything and closed before our end went out: what it
                // sent is still queued, and the close code decides.
                _ = closed
            }
            var received: Int64 = 0
            progress(0, size)
            while let chunk = try await stream.receive() {
                received += Int64(chunk.count)
                guard received <= size else {
                    throw DownloadFailed(Reason.with(Reason.incomplete, "\(received) > \(size)"))
                }
                do {
                    try handle.write(contentsOf: chunk)
                } catch {
                    throw DownloadFailed(Reason.writeFailed)
                }
                progress(received, size)
            }
            try Task.checkCancellation()
            let code = await stream.waitForClose(timeout: closeTimeout)
            try Task.checkCancellation()
            guard code == 1000 else {
                throw DownloadFailed(
                    code == 0 ? Reason.connectionLost : Reason.with(Reason.endedByMac, "\(code)"))
            }
            guard received == size else {
                throw DownloadFailed(Reason.with(Reason.incomplete, "\(received) / \(size)"))
            }
            do {
                try handle.close()
                handleOpen = false
                // rename(2): the destination is replaced in one step, never seen half written.
                guard rename(temporary.path, destination.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
            } catch {
                throw DownloadFailed(Reason.writeFailed)
            }
            moved = true
            TrikeLog.log("transfer", "download done, \(received) bytes")
        } catch {
            stream.cancel()
            if Task.isCancelled {
                TrikeLog.log("transfer", "download cancelled")
                throw CancellationError()
            }
            TrikeLog.log("transfer", "download failed: \(TrikeLog.describe(error))")
            throw error
        }
    }

    /// A readable reason for a listing or a download that failed: `FileTransfer.Reason` keys for
    /// the cases the app explains, the server's message otherwise.
    public static func downloadReason(for error: any Error) -> String {
        switch error {
        case let failed as DownloadFailed: return failed.reason
        case let rex as RexError where rex.code == "conflict": return Reason.downloadConflict
        case let rex as RexError where rex.code == "bad_request": return Reason.notAFile
        case let closed as ConnectionClosed where closed.code == 0 || closed.code == 1000:
            return Reason.connectionLost
        case is CocoaError: return Reason.writeFailed
        default: return reason(for: error)
        }
    }

    /// The path of a `terminal.pwd` result (`{pwd: "file://host/a%20b"}`, or the URL alone):
    /// "/a b". The host is dropped (it may be empty); nil for another scheme or no path.
    public static func pwdPath(_ result: JSONValue) -> String? {
        guard let text = (result["pwd"] ?? result).stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
            !text.isEmpty
        else { return nil }
        if text.hasPrefix("/") { return text }  // a bare path, as it is
        guard text.lowercased().hasPrefix("file://") else { return nil }
        let rest = text.dropFirst("file://".count)
        guard let slash = rest.firstIndex(of: "/") else { return nil }
        var path = rest[slash...]
        if let end = path.firstIndex(where: { $0 == "?" || $0 == "#" }) { path = path[..<end] }
        guard let decoded = String(path).removingPercentEncoding, !decoded.isEmpty else { return nil }
        return decoded
    }
}
