import Foundation

/// A host, session or tab (Rex window) as App Intents and Spotlight name it. Encoded as
/// `"<host UUID>"`, `"<host UUID>|<session ID>"` or `"<host UUID>|<session ID>|<window ID>"`; a `|`
/// or `%` inside a Rex ID is percent-escaped so the parts always split back.
public enum EntityID: Hashable, Sendable {
    case host(UUID)
    case session(host: UUID, session: String)
    case tab(host: UUID, session: String, window: String)

    public var hostID: UUID {
        switch self {
        case .host(let id), .session(let id, _), .tab(let id, _, _): id
        }
    }

    public var sessionID: String? {
        switch self {
        case .host: nil
        case .session(_, let session), .tab(_, let session, _): session
        }
    }

    public var rawValue: String {
        switch self {
        case .host(let host): host.uuidString
        case .session(let host, let session): [host.uuidString, Self.escape(session)].joined(separator: "|")
        case .tab(let host, let session, let window):
            [host.uuidString, Self.escape(session), Self.escape(window)].joined(separator: "|")
        }
    }

    /// Nil for anything `rawValue` cannot have made (a wrong part count, an empty or badly escaped
    /// part, a host that is not a UUID).
    public init?(rawValue: String) {
        let parts = rawValue.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard let first = parts.first, let host = UUID(uuidString: first) else { return nil }
        let rest = parts.dropFirst().map(Self.unescape)
        guard rest.allSatisfy({ $0?.isEmpty == false }) else { return nil }
        switch rest.count {
        case 0: self = .host(host)
        case 1: self = .session(host: host, session: rest[0]!)
        case 2: self = .tab(host: host, session: rest[0]!, window: rest[1]!)
        default: return nil
        }
    }

    private static func escape(_ part: String) -> String {
        part.replacingOccurrences(of: "%", with: "%25").replacingOccurrences(of: "|", with: "%7C")
    }

    private static func unescape(_ part: String) -> String? {
        part.removingPercentEncoding
    }
}

/// What the app last saw of each host's sessions and tabs, kept on the device so App Intents can
/// answer while the app is not connected, and so the Spotlight index changes only by what changed.
/// Titles are terminal content (already on the home screen); they never leave the device.
public struct EntitySnapshot: Codable, Sendable, Equatable {
    public struct Tab: Codable, Sendable, Hashable {
        public let id: String
        /// `WindowSummary.displayName`; nil when the app shows its own "Tab".
        public let title: String?
        /// The focused pane's program name (`ProgramIdentity.name`).
        public let program: String?

        public init(id: String, title: String?, program: String?) {
            self.id = id
            self.title = title
            self.program = program
        }

        /// A tab title as it is saved: without the marks programs animate at its start (Braille
        /// spinners, dingbat asterisks, dots and circles, any other symbol) and the spaces around
        /// it, so a spinner turning is no change. Nil when nothing is left.
        public static func normalizedTitle(_ title: String?) -> String? {
            guard let title else { return nil }
            var scalars = Substring(title).unicodeScalars[...]
            while let first = scalars.first, isLeadingMark(first) {
                scalars = scalars.dropFirst()
            }
            let text = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }

        private static let marks: Set<Unicode.Scalar> = ["·", "•", "●", "○", "◐", "◑", "◒", "◓", "⏺"]

        private static func isLeadingMark(_ scalar: Unicode.Scalar) -> Bool {
            if scalar.properties.isWhitespace || marks.contains(scalar) { return true }
            switch scalar.value {
            case 0x2800...0x28FF, 0x2722...0x273D: return true  // Braille spinners, dingbat asterisks
            default: break
            }
            switch scalar.properties.generalCategory {
            case .otherSymbol, .modifierSymbol: return true
            default: return false
            }
        }
    }

    public struct Session: Codable, Sendable, Hashable {
        public let id: String
        /// Rex's label; empty when the app shows its own "Session".
        public let label: String
        public let tabs: [Tab]

        public init(id: String, label: String, tabs: [Tab]) {
            self.id = id
            self.label = label
            self.tabs = tabs
        }
    }

    public struct HostEntry: Codable, Sendable, Hashable {
        public let id: UUID
        public let name: String
        public let sessions: [Session]

        public init(id: UUID, name: String, sessions: [Session]) {
            self.id = id
            self.name = name
            self.sessions = sessions
        }

        /// The same entry, programs aside: the foreground program changes with every command a
        /// shell runs, which alone is not worth an update.
        public func sameIgnoringPrograms(_ other: HostEntry) -> Bool {
            id == other.id && name == other.name
                && sessions.map(Self.withoutPrograms) == other.sessions.map(Self.withoutPrograms)
        }

        private static func withoutPrograms(_ session: Session) -> Session {
            Session(id: session.id, label: session.label, tabs: session.tabs.map { Tab(id: $0.id, title: $0.title, program: nil) })
        }
    }

    /// In the app's host order.
    public private(set) var hosts: [HostEntry]

    public init(hosts: [HostEntry] = []) {
        self.hosts = hosts
    }

    public func host(_ id: UUID) -> HostEntry? {
        hosts.first { $0.id == id }
    }

    /// Replaces the host's entry (or appends it). An entry that differs only in programs is kept
    /// as it is (`HostEntry.sameIgnoringPrograms`). Returns whether anything changed.
    @discardableResult
    public mutating func update(_ entry: HostEntry) -> Bool {
        if let index = hosts.firstIndex(where: { $0.id == entry.id }) {
            guard !hosts[index].sameIgnoringPrograms(entry) else { return false }
            hosts[index] = entry
        } else {
            hosts.append(entry)
        }
        return true
    }

    /// Drops the host's entry. Returns whether there was one.
    @discardableResult
    public mutating func remove(host id: UUID) -> Bool {
        let count = hosts.count
        hosts.removeAll { $0.id == id }
        return hosts.count != count
    }

    /// Keeps only `ids`' entries, in that order. Returns the IDs dropped.
    @discardableResult
    public mutating func keep(hosts ids: [UUID]) -> [UUID] {
        let dropped = hosts.map(\.id).filter { !ids.contains($0) }
        hosts = ids.compactMap { id in hosts.first { $0.id == id } }
        return dropped
    }

    /// Every host, session and tab, flattened.
    public var records: [EntityRecord] {
        hosts.flatMap(\.records)
    }

    /// Every record without its program: what Siri's phrases know the entities by. Equal lists mean
    /// the App Shortcut parameters need no update.
    public var names: [EntityRecord] {
        records.map {
            EntityRecord(id: $0.id, title: $0.title, program: nil, sessionLabel: $0.sessionLabel, hostName: $0.hostName)
        }
    }

    public func record(_ id: EntityID) -> EntityRecord? {
        host(id.hostID)?.records.first { $0.id == id }
    }
}

/// One host, session or tab with the names it is found by and shown with (a search result, an
/// entity in Shortcuts).
public struct EntityRecord: Sendable, Hashable {
    public let id: EntityID
    /// The host's name, the session's label (may be empty) or the tab's title (nil: the app's "Tab").
    public let title: String?
    /// A tab's program.
    public let program: String?
    /// A session's or tab's session label (may be empty); nil for a host.
    public let sessionLabel: String?
    public let hostName: String

    public init(id: EntityID, title: String?, program: String?, sessionLabel: String?, hostName: String) {
        self.id = id
        self.title = title
        self.program = program
        self.sessionLabel = sessionLabel
        self.hostName = hostName
    }

    /// `text` (trimmed; empty matches everything) is in any of the names, ignoring case and
    /// diacritics.
    public func matches(_ text: String) -> Bool {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        return [title, program, sessionLabel, hostName].contains { name in
            name?.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
    }
}

extension EntitySnapshot.HostEntry {
    /// The host, then each session followed by its tabs.
    public var records: [EntityRecord] {
        var records = [EntityRecord(id: .host(id), title: name, program: nil, sessionLabel: nil, hostName: name)]
        for session in sessions {
            records.append(
                EntityRecord(
                    id: .session(host: id, session: session.id), title: session.label, program: nil,
                    sessionLabel: session.label, hostName: name))
            for tab in session.tabs {
                records.append(
                    EntityRecord(
                        id: .tab(host: id, session: session.id, window: tab.id), title: tab.title,
                        program: tab.program, sessionLabel: session.label, hostName: name))
            }
        }
        return records
    }
}

/// What changes in the search index when a host's entry goes from `old` to `new`: the records to
/// (re)index (new, or shown differently: a renamed host changes every record's description) and
/// the IDs to delete.
public struct EntityIndexChange: Sendable, Equatable {
    public let indexed: [EntityRecord]
    public let removed: [EntityID]

    public var isEmpty: Bool { indexed.isEmpty && removed.isEmpty }

    public init(indexed: [EntityRecord], removed: [EntityID]) {
        self.indexed = indexed
        self.removed = removed
    }

    /// `old` nil: everything in `new` is indexed; `new` nil: everything in `old` is removed. Records
    /// keep `new`'s order; removals `old`'s.
    public static func between(_ old: EntitySnapshot.HostEntry?, _ new: EntitySnapshot.HostEntry?)
        -> EntityIndexChange
    {
        let before = old?.records ?? []
        let after = new?.records ?? []
        let previous = Dictionary(before.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let current = Set(after.map(\.id))
        return EntityIndexChange(
            indexed: after.filter { previous[$0.id] != $0 },
            removed: before.map(\.id).filter { !current.contains($0) })
    }
}
