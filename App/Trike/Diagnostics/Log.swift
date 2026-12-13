import Foundation
import Observation
import OSLog
import TrikeClient
import TrikeSession

/// The app's log: every line goes to the unified log (`Logger`) and to a rolling text
/// file, `Application Support/logs/trike.log`, as `ISO8601 [category] message`. The file keeps the
/// last 6 hours and at most 5 MB (`LogTrim`); a diagnostics report reads it.
///
/// Lines come from `TrikeLog` (TrikeKit and the app alike) and follow its rules: fixed English
/// phrases with IDs and numbers, never a secret, an address, a name, a title, a path or terminal
/// content.
///
/// Writes go through one serial queue; everything below `queue` is confined to it.
final class DiagnosticsLog: LogSink, @unchecked Sendable {
    static let shared = DiagnosticsLog()

    static let subsystem = "com.liuchengwu.trike"
    static let maxBytes = 5 * 1024 * 1024
    static let maxAge: TimeInterval = 6 * 3600
    /// What a rewrite for age keeps: a bit less than `maxAge`, so the next one is half an hour off.
    static let keepAge: TimeInterval = 5.5 * 3600
    /// How often at most the age of the oldest line is looked at.
    static let ageCheckInterval: TimeInterval = 15 * 60

    /// `Application Support/logs/trike.log`; nil if the folder could not be made (lines then
    /// reach the unified log only).
    let fileURL: URL?

    private let queue = DispatchQueue(label: "trike.diagnostics-log", qos: .utility)
    private var handle: FileHandle?
    private var size = 0
    /// The time of the file's first line; nil while it is empty or unread.
    private var oldest: Date?
    private var lastAgeCheck = Date.distantPast
    private var loggers: [String: Logger] = [:]

    private init() {
        let files = FileManager.default
        if var directory = try? files.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        {
            directory.appendPathComponent("logs", isDirectory: true)
            try? files.createDirectory(at: directory, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? directory.setResourceValues(values)
            fileURL = directory.appendingPathComponent("trike.log")
        } else {
            fileURL = nil
        }
    }

    /// Makes this the sink of every `TrikeLog` line, and writes the launch line.
    func install() {
        TrikeLog.sink = self
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        TrikeLog.log("app", "launched, version \(version) (\(build))")
    }

    func log(_ category: String, _ message: String) {
        let date = Date()
        queue.async { self.write(date, category, message) }
    }

    /// The file's lines, oldest first, once every line logged before this call is written.
    func lines() async -> [String] {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.readLines().map(String.init)) }
        }
    }

    // MARK: on the queue

    private func write(_ date: Date, _ category: String, _ message: String) {
        // One entry, one line: a stray newline must not forge another entry.
        let flat = message.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
        logger(category).log("\(flat, privacy: .public)")
        guard let fileURL, let handle = openHandle(fileURL) else { return }
        let data = Data("\(LogTrim.timestamp(date)) [\(category)] \(flat)\n".utf8)
        do {
            try handle.write(contentsOf: data)
        } catch {
            close()  // reopened (and its size read again) on the next line
            return
        }
        size += data.count
        if oldest == nil { oldest = date }
        var due = size > Self.maxBytes
        if !due, let oldest, date.timeIntervalSince(oldest) > Self.maxAge,
            date.timeIntervalSince(lastAgeCheck) > Self.ageCheckInterval
        {
            lastAgeCheck = date
            due = true
        }
        if due { rotate(now: date) }
    }

    private func logger(_ category: String) -> Logger {
        if let logger = loggers[category] { return logger }
        let logger = Logger(subsystem: Self.subsystem, category: category)
        loggers[category] = logger
        return logger
    }

    private func openHandle(_ url: URL) -> FileHandle? {
        if let handle { return handle }
        let files = FileManager.default
        if !files.fileExists(atPath: url.path) {
            guard files.createFile(atPath: url.path, contents: nil) else { return nil }
        }
        guard let handle = try? FileHandle(forWritingTo: url) else { return nil }
        size = Int((try? handle.seekToEnd()) ?? 0)
        oldest = firstLineDate(url)
        self.handle = handle
        return handle
    }

    /// The time on the file's first line, read from its first bytes only.
    private func firstLineDate(_ url: URL) -> Date? {
        guard let reader = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? reader.close() }
        guard let head = try? reader.read(upToCount: 64) else { return nil }
        return LogTrim.date(of: Substring(String(decoding: head, as: UTF8.self)))
    }

    private func close() {
        try? handle?.close()
        handle = nil
    }

    private func readLines() -> [Substring] {
        guard let fileURL, let data = try? Data(contentsOf: fileURL) else { return [] }
        return String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: true)
    }

    /// Rewrites the file with what `LogTrim` keeps: the lines of the last 5.5 hours (`keepAge`),
    /// and only the newer half of those if they are still over 5 MB.
    private func rotate(now: Date) {
        guard let fileURL else { return }
        close()
        let kept = LogTrim.trimmed(readLines(), now: now, maxAge: Self.keepAge, maxBytes: Self.maxBytes)
        let text = kept.isEmpty ? "" : kept.joined(separator: "\n") + "\n"
        try? Data(text.utf8).write(to: fileURL, options: .atomic)
        oldest = nil
        // Reopened (size and oldest line read again) on the next line.
    }
}

/// "Recording" (Settings → Diagnostics → Start Recording): `TrikeLog.detail` lines (per-message
/// sizes, state transitions) go to the log too, for 30 minutes at most. The end time is saved, so
/// a recording survives the app being ended and restarted within it.
@MainActor
@Observable
final class DiagnosticsRecorder {
    static let shared = DiagnosticsRecorder()
    static let duration: TimeInterval = 30 * 60
    static let untilKey = "diagnostics.recordingUntil"

    /// When the running recording stops by itself; nil while not recording.
    private(set) var until: Date?
    @ObservationIgnored private var timer: Task<Void, Never>?

    var isRecording: Bool { until != nil }

    private init() {}

    /// At launch: carries on a recording saved as running.
    func restore() {
        let saved = UserDefaults.standard.object(forKey: Self.untilKey) as? Date
        guard let saved, saved > Date() else {
            UserDefaults.standard.removeObject(forKey: Self.untilKey)
            return
        }
        begin(until: saved)
        TrikeLog.log("diagnostics", "recording continues after a relaunch")
    }

    func start() {
        guard until == nil else { return }
        let end = Date().addingTimeInterval(Self.duration)
        UserDefaults.standard.set(end, forKey: Self.untilKey)
        begin(until: end)
        TrikeLog.log("diagnostics", "recording started, for 30 minutes at most")
    }

    func stop() {
        guard until != nil else { return }
        TrikeLog.log("diagnostics", "recording stopped")
        timer?.cancel()
        timer = nil
        until = nil
        TrikeLog.recording = false
        UserDefaults.standard.removeObject(forKey: Self.untilKey)
    }

    private func begin(until end: Date) {
        until = end
        TrikeLog.recording = true
        timer?.cancel()
        timer = Task { [weak self] in
            // A wall-clock end: checked again after a sleep that the app's suspension stretched.
            while !Task.isCancelled {
                let left = end.timeIntervalSinceNow
                if left <= 0 { break }
                try? await Task.sleep(for: .seconds(min(left, 60)))
            }
            guard !Task.isCancelled, let self, self.until == end else { return }
            self.stop()
        }
    }
}
