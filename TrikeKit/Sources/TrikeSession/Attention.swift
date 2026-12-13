import Foundation

/// Decides when a block newly needs the user (for banners and the activity view). Only `blocked`
/// and `error` count. One request is news once: it is identified by state, kind and message
/// (`BlockStatus.message`), not by the title, which programs animate while they wait.
public struct AttentionLedger: Sendable {
    private var stamps: [String: String] = [:]

    public init() {}

    /// The blocks currently recorded as needing the user.
    public var pending: Set<String> { Set(stamps.keys) }

    /// Takes the latest summarized statuses by block ID. `raised` are blocks with a new request,
    /// `settled` are blocks that no longer need the user. A block missing from `statuses` settles
    /// only when `complete` is true (a partial refresh proves nothing about absent blocks).
    public mutating func observe(_ statuses: [String: BlockStatus], complete: Bool) -> (
        raised: [String], settled: [String]
    ) {
        var raised: [String] = []
        var settled: [String] = []
        for (blockID, status) in statuses {
            if let stamp = Self.stamp(status) {
                if stamps[blockID] != stamp {
                    stamps[blockID] = stamp
                    raised.append(blockID)
                }
            } else if stamps.removeValue(forKey: blockID) != nil {
                settled.append(blockID)
            }
        }
        if complete {
            for blockID in stamps.keys where statuses[blockID] == nil {
                stamps.removeValue(forKey: blockID)
                settled.append(blockID)
            }
        }
        return (raised.sorted(), settled.sorted())
    }

    /// Nil unless the status needs the user.
    static func stamp(_ status: BlockStatus) -> String? {
        guard status.state == .blocked || status.state == .error else { return nil }
        return ["\(status.state.rawValue)", status.kind?.rawValue ?? "", status.message ?? ""].joined(
            separator: "\u{0}")
    }
}

/// Per window: when there was last news (done / blocked / error) and when the user last looked.
/// Keys are `"\(hostID.uuidString)/\(sessionID)/\(windowID)"`. Codable so the app can persist it.
/// Entries untouched for 7 days are dropped on `noteNews` / `markSeen`.
public struct UnreadLedger: Sendable, Codable {
    public static let retention: TimeInterval = 7 * 24 * 60 * 60

    struct Entry: Sendable, Codable, Hashable {
        var news: Date?
        var seen: Date?
        /// When the entry last changed; what expiry looks at.
        var touched: Date
    }

    private(set) var entries: [String: Entry] = [:]

    public init() {}

    public mutating func noteNews(windowKey: String, at date: Date, now: Date = Date()) {
        prune(now: now)
        var entry = entries[windowKey] ?? Entry(touched: now)
        entry.news = max(entry.news ?? date, date)
        entry.touched = now
        entries[windowKey] = entry
    }

    public mutating func markSeen(windowKey: String, at date: Date, now: Date = Date()) {
        prune(now: now)
        var entry = entries[windowKey] ?? Entry(touched: now)
        entry.seen = max(entry.seen ?? date, date)
        entry.touched = now
        entries[windowKey] = entry
    }

    /// Makes the window read as unread until it is next seen.
    public mutating func markUnread(windowKey: String, now: Date = Date()) {
        var entry = entries[windowKey] ?? Entry(touched: now)
        entry.seen = nil
        entry.news = entry.news ?? Date.distantPast.addingTimeInterval(1)
        entry.touched = now
        entries[windowKey] = entry
    }

    public func isUnread(windowKey: String) -> Bool {
        guard let entry = entries[windowKey], let news = entry.news else { return false }
        guard let seen = entry.seen else { return true }
        return news > seen
    }

    private mutating func prune(now: Date) {
        let cutoff = now.addingTimeInterval(-Self.retention)
        entries = entries.filter { $0.value.touched >= cutoff }
    }
}
