import CryptoKit
import Foundation
import Synchronization

/// Downloaded files, kept by the Mac's version tag so an unchanged file opens again without being
/// sent: `Caches/downloads/<host id>/<sha256 of the path>/<name>`, with a sidecar
/// `<sha256>.json` beside the folder: `{version, size, at, name}` (`at`: the last time it was
/// downloaded or opened). At most `cap` bytes in all: after each download the least recently
/// used entries go first (never one on screen or being written). The system may also clear Caches when the phone is short on space; a
/// missing file is simply downloaded again.
///
/// An actor: the file work stays off the main thread, and one change at a time.
actor DownloadCache {
    static let shared = DownloadCache(
        root: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("downloads", isDirectory: true))

    /// 200 MB.
    static let cap: Int64 = 200 * 1000 * 1000

    /// A cached copy.
    struct Entry: Sendable {
        let file: URL
        let version: String?
        let size: Int64
    }

    private struct Sidecar: Codable {
        var version: String?
        var size: Int64
        var at: Date
        var name: String
    }

    private let root: URL
    private let files = FileManager.default
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(root: URL) {
        self.root = root
        encoder.dateEncodingStrategy = .iso8601
        decoder.dateDecodingStrategy = .iso8601
    }

    /// The cached copy of `path` on `host`, if its file is there with the size recorded.
    func entry(host: UUID, path: String) -> Entry? {
        let key = Self.key(path)
        guard let sidecar = readSidecar(host: host, key: key) else { return nil }
        let file = folder(host: host, key: key).appendingPathComponent(sidecar.name)
        guard Self.size(of: file) == sidecar.size else { return nil }
        return Entry(file: file, version: sidecar.version, size: sidecar.size)
    }

    /// Where a download of `path` named `name` goes (`FileTransfer.stream` writes it atomically).
    func destination(host: UUID, path: String, name: String) -> URL {
        folder(host: host, key: Self.key(path)).appendingPathComponent(Self.safeName(name))
    }

    /// A download of `path` is about to replace the cached copy: its sidecar goes first, so a
    /// copy that is half replaced (or not at all, on a failure) is never taken for that version.
    func forget(host: UUID, path: String) {
        try? files.removeItem(at: sidecarURL(host: host, key: Self.key(path)))
    }

    /// Records a finished download at `file` (from `destination`, already renamed into place): its
    /// sidecar, and the entry's older file if the name changed. Then trims the cache, keeping this
    /// entry.
    func record(host: UUID, path: String, file: URL, version: String?, size: Int64) {
        let key = Self.key(path)
        let name = file.lastPathComponent
        let folder = folder(host: host, key: key)
        for other in (try? files.contentsOfDirectory(atPath: folder.path)) ?? [] where other != name {
            // An earlier name of the same path; not a download that is still being written.
            if !other.hasSuffix(Self.partialSuffix) { try? files.removeItem(at: folder.appendingPathComponent(other)) }
        }
        writeSidecar(Sidecar(version: version, size: size, at: Date(), name: name), host: host, key: key)
        trim(keeping: folder)
    }

    /// The cached copy was opened again: it is the most recently used.
    func touch(host: UUID, path: String) {
        let key = Self.key(path)
        guard var sidecar = readSidecar(host: host, key: key) else { return }
        sidecar.at = Date()
        writeSidecar(sidecar, host: host, key: key)
    }

    /// `file` is on screen (a preview): its entry is not trimmed until `release`. Synchronous, so
    /// a view's appear and disappear apply in their order.
    nonisolated func hold(_ file: URL) {
        held.withLock { $0[Self.folderKey(of: file), default: 0] += 1 }
    }

    nonisolated func release(_ file: URL) {
        let key = Self.folderKey(of: file)
        held.withLock { held in
            guard let count = held[key] else { return }
            held[key] = count > 1 ? count - 1 : nil
        }
    }

    /// The previews on screen, by their entry folder (`hold` / `release`).
    private nonisolated let held = Mutex<[String: Int]>([:])

    /// What `FileTransfer.stream` names its temporary file.
    private static let partialSuffix = ".download"
    /// A temporary file newer than this is a download under way.
    private static let partialLife: TimeInterval = 60 * 60

    private nonisolated static func folderKey(of file: URL) -> String {
        file.deletingLastPathComponent().standardizedFileURL.path
    }

    /// Deletes the least recently used entries until the cache holds at most `cap` bytes. Kept
    /// whatever the size: `kept` (the folder just downloaded into), the entries on screen
    /// (`hold`), and folders with a download under way (a temporary file under an hour old).
    /// Folders without a sidecar and with nothing under way, unchanged for a day (a download that
    /// failed, or a copy whose replacement did), go too.
    private func trim(keeping kept: URL?) {
        struct Item {
            let sidecar: URL
            let folder: URL
            let size: Int64
            let at: Date
        }
        var items: [Item] = []
        let now = Date()
        let hosts = (try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        for host in hosts {
            let children =
                (try? files.contentsOfDirectory(at: host, includingPropertiesForKeys: [.contentModificationDateKey]))
                ?? []
            var sidecars: Set<String> = []
            for child in children where child.pathExtension == "json" {
                let folder = child.deletingPathExtension()
                sidecars.insert(folder.lastPathComponent)
                guard let data = try? Data(contentsOf: child), let sidecar = try? decoder.decode(Sidecar.self, from: data)
                else {
                    try? files.removeItem(at: child)
                    continue
                }
                items.append(Item(sidecar: child, folder: folder, size: sidecar.size, at: sidecar.at))
            }
            for child in children where child.pathExtension.isEmpty && !sidecars.contains(child.lastPathComponent) {
                let modified = (try? child.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                guard let modified, now.timeIntervalSince(modified) > 24 * 60 * 60, !isBusy(child, now: now) else {
                    continue
                }
                try? files.removeItem(at: child)
            }
        }
        let keptKey = kept?.standardizedFileURL.path
        let held = held.withLock { $0 }
        var total = items.reduce(Int64(0)) { $0 + $1.size }
        for item in items.sorted(by: { $0.at < $1.at }) {
            guard total > Self.cap else { break }
            let key = item.folder.standardizedFileURL.path
            if key == keptKey || held[key] != nil || isBusy(item.folder, now: now) { continue }
            try? files.removeItem(at: item.sidecar)
            try? files.removeItem(at: item.folder)
            total -= item.size
        }
    }

    /// `folder` holds a temporary file under an hour old: a download is being written there.
    private func isBusy(_ folder: URL, now: Date) -> Bool {
        let children =
            (try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return children.contains { child in
            guard child.lastPathComponent.hasSuffix(Self.partialSuffix),
                let modified = (try? child.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate
            else { return false }
            return now.timeIntervalSince(modified) < Self.partialLife
        }
    }

    // MARK: paths

    private func hostFolder(_ host: UUID) -> URL {
        root.appendingPathComponent(host.uuidString, isDirectory: true)
    }

    private func folder(host: UUID, key: String) -> URL {
        hostFolder(host).appendingPathComponent(key, isDirectory: true)
    }

    private func sidecarURL(host: UUID, key: String) -> URL {
        hostFolder(host).appendingPathComponent(key + ".json")
    }

    private func readSidecar(host: UUID, key: String) -> Sidecar? {
        guard let data = try? Data(contentsOf: sidecarURL(host: host, key: key)) else { return nil }
        return try? decoder.decode(Sidecar.self, from: data)
    }

    private func writeSidecar(_ sidecar: Sidecar, host: UUID, key: String) {
        guard let data = try? encoder.encode(sidecar) else { return }
        try? files.createDirectory(at: hostFolder(host), withIntermediateDirectories: true)
        try? data.write(to: sidecarURL(host: host, key: key), options: .atomic)
    }

    /// The hex SHA-256 of the path: one folder per file, whatever characters its path has.
    private static func key(_ path: String) -> String {
        SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// A name that stays one path component (Rex sends the file's own name; this is a guard).
    private static func safeName(_ name: String) -> String {
        let cleaned = name.replacingOccurrences(of: "/", with: "_")
        return cleaned.isEmpty || cleaned == "." || cleaned == ".." ? "download" : cleaned
    }

    private static func size(of file: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value
    }

}
