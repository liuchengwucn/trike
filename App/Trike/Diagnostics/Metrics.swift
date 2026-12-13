import Foundation
import MetricKit
import TrikeClient

/// MetricKit's diagnostics: every `MXDiagnosticPayload` (crashes, hangs, disk writes,
/// CPU exceptions, launch problems) is kept as its JSON in `Application Support/metrics/`, the
/// latest `keep` of them and at most `maxBytes` together. The diagnostics report lists their counts by date and attaches the raw
/// JSON as a second file.
///
/// iOS delivers payloads at most once a day (on the next launch for a crash), and never in the
/// simulator.
final class MetricsStore: NSObject, MXMetricManagerSubscriber, Sendable {
    static let shared = MetricsStore()
    static let keep = 10
    static let maxBytes = 5 * 1024 * 1024

    /// `Application Support/metrics`; nil if it could not be made.
    let directory: URL?

    private override init() {
        let files = FileManager.default
        if var directory = try? files.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        {
            directory.appendPathComponent("metrics", isDirectory: true)
            try? files.createDirectory(at: directory, withIntermediateDirectories: true)
            self.directory = directory
        } else {
            directory = nil
        }
        super.init()
    }

    func start() {
        MXMetricManager.shared.add(self)
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        guard let directory else { return }
        for payload in payloads {
            let stamp = payload.timeStampBegin.formatted(Self.fileStamp)
            let url = directory.appendingPathComponent("diagnostic-\(stamp)-\(UUID().uuidString.prefix(8)).json")
            try? payload.jsonRepresentation().write(to: url, options: .atomic)
        }
        prune()
        TrikeLog.log("metrics", "received \(payloads.count) MetricKit diagnostic payload(s)")
    }

    /// The saved payloads, newest first.
    func files() -> [URL] {
        guard let directory,
            let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
        else { return [] }
        // The stamp in the name sorts by time.
        return names.filter { $0.hasPrefix("diagnostic-") && $0.hasSuffix(".json") }.sorted(by: >)
            .map { directory.appendingPathComponent($0) }
    }

    /// Keeps the newest payloads that fit in `keep` files and `maxBytes` together.
    private func prune() {
        var count = 0
        var bytes = 0
        for url in files() {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            if count < Self.keep, bytes + size <= Self.maxBytes {
                count += 1
                bytes += size
            } else {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    /// One line per day with payloads, newest first: "2026-12-12: 1 crash, 2 hangs, …".
    func summaryLines() -> [String] {
        var byDay: [String: [String: Int]] = [:]
        for url in files() {
            guard let data = try? Data(contentsOf: url),
                let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { continue }
            // "diagnostic-20261212T101500Z-…": the day of the payload's period.
            let name = url.lastPathComponent
            let digits = name.dropFirst("diagnostic-".count).prefix(8)
            let day = digits.count == 8 ? "\(digits.prefix(4))-\(digits.dropFirst(4).prefix(2))-\(digits.suffix(2))" : "?"
            var counts = byDay[day] ?? [:]
            for (key, label) in Self.kinds {
                counts[label, default: 0] += (json[key] as? [Any])?.count ?? 0
            }
            byDay[day] = counts
        }
        return byDay.keys.sorted(by: >).map { day in
            let counts = byDay[day] ?? [:]
            let parts = Self.kinds.map { _, label in "\(counts[label] ?? 0) \(label)" }
            return "\(day): " + parts.joined(separator: ", ")
        }
    }

    /// Every saved payload's JSON, as one JSON array (newest first); nil when there is none.
    func rawJSON() -> Data? {
        let payloads = files().compactMap { url -> Any? in
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? JSONSerialization.jsonObject(with: data)
        }
        guard !payloads.isEmpty else { return nil }
        return try? JSONSerialization.data(withJSONObject: payloads, options: [.prettyPrinted, .sortedKeys])
    }

    /// The payload's lists, with the words the summary uses for them.
    private static let kinds: [(String, String)] = [
        ("crashDiagnostics", "crashes"), ("hangDiagnostics", "hangs"),
        ("diskWriteExceptionDiagnostics", "disk-write reports"), ("cpuExceptionDiagnostics", "CPU reports"),
        ("appLaunchDiagnostics", "launch reports"),
    ]

    /// "20261212T101500Z": sorts by time, and starts with the day.
    private static let fileStamp = Date.ISO8601FormatStyle(dateSeparator: .omitted, timeSeparator: .omitted)
}
