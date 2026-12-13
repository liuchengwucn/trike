import AppIntents
import Foundation
import TrikeClient
import TrikeSession

/// The hosts, sessions and tabs App Intents and Spotlight know: a snapshot of each
/// host's lists, taken after its syncs and saved on the device as `Application Support/
/// entities.v1.json` (excluded from backups: it is rebuilt from the hosts). Entity queries read the
/// file, so Shortcuts and Siri can pick a tab while the app is not connected. Each change of a
/// host's entry updates the Spotlight index by the difference (`SpotlightIndex`); the first one in
/// a run replaces the host's items outright.
///
/// The lists change on every status update; titles can change several times a second (a program's
/// spinner, dropped by `Tab.normalizedTitle`; a program change alone is no change either). So a
/// change is looked at `settleDelay` after the first update, at most once per that time per host,
/// and only against complete, current lists. Siri's parameters are updated only when the IDs or
/// names change, at most every `shortcutsInterval` (and when the app goes to the background).
@MainActor
final class EntityStore {
    nonisolated static let fileName = "entities.v1.json"
    static let settleDelay: Duration = .seconds(3)
    static let shortcutsInterval: Duration = .seconds(60)

    private(set) var snapshot: EntitySnapshot
    /// A pending look at each host's lists.
    private var pending: [UUID: Task<Void, Never>] = [:]
    /// The hosts whose items were replaced in the index in this run.
    private var reindexed: Set<UUID> = []
    /// The names Siri's parameters were last updated with (`EntitySnapshot.names`).
    private var shortcutNames: [EntityRecord]
    private var lastShortcutsUpdate: ContinuousClock.Instant?
    /// A queued update of Siri's parameters (`shortcutsInterval` after the last).
    private var shortcutsTask: Task<Void, Never>?

    init() {
        let saved = Self.loadSaved()
        snapshot = saved ?? EntitySnapshot()
        shortcutNames = snapshot.names
        // Nothing (readable) says what an earlier run indexed: start the index afresh.
        if saved?.hosts.isEmpty != false { SpotlightIndex.removeAll() }
    }

    // MARK: file

    nonisolated static var fileURL: URL? {
        guard
            let directory = try? FileManager.default.url(
                for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        else { return nil }
        return directory.appendingPathComponent(fileName)
    }

    /// The saved snapshot (empty when there is none or it is unreadable). Any thread: the entity
    /// queries call it.
    nonisolated static func load() -> EntitySnapshot {
        loadSaved() ?? EntitySnapshot()
    }

    /// Nil when there is no file or it is unreadable.
    nonisolated private static func loadSaved() -> EntitySnapshot? {
        guard let url = fileURL, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(EntitySnapshot.self, from: data)
    }

    private func save() {
        guard var url = Self.fileURL, let data = try? JSONEncoder().encode(snapshot) else { return }
        do {
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            // An atomic write replaces the file, and with it the flag.
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try url.setResourceValues(values)
        } catch {
            TrikeLog.log("entities", "snapshot not saved: \(TrikeLog.describe(error))")
        }
    }

    // MARK: changes

    /// The hosts the app has now, in order (at launch): entries of hosts that are gone go, with
    /// their search items.
    func keep(hosts ids: [UUID]) {
        let dropped = snapshot.keep(hosts: ids)
        guard !dropped.isEmpty else { return }
        save()
        for id in dropped { SpotlightIndex.removeHost(id) }
        namesMayHaveChanged()
    }

    /// `host`'s lists (or name) changed: its entry is looked at once they settle.
    func listsChanged(_ host: HostModel) {
        guard pending[host.id] == nil else { return }
        let id = host.id
        pending[id] = Task { [weak self, weak host] in
            try? await Task.sleep(for: Self.settleDelay)
            guard let self, !Task.isCancelled else { return }
            pending[id] = nil
            if let host { commit(host) }
        }
    }

    /// The host was removed: its entry and its search items go.
    func remove(host id: UUID) {
        pending.removeValue(forKey: id)?.cancel()
        reindexed.remove(id)
        let removed = snapshot.remove(host: id)
        SpotlightIndex.removeHost(id)
        if removed {
            save()
            namesMayHaveChanged()
        }
    }

    /// The app goes to the background: Siri gets the names now rather than after the interval.
    func didEnterBackground() {
        guard shortcutsTask != nil else { return }
        updateShortcuts()
    }

    /// Takes `host`'s entry from its lists, when they are complete and current; a host whose lists
    /// are not (disconnected, offline) keeps its last entry, under its current name. Updates the
    /// file, the index and Siri's parameters by what changed.
    private func commit(_ host: HostModel) {
        let old = snapshot.host(host.id)
        let entry: EntitySnapshot.HostEntry
        if host.host.monitored, host.listsLoaded, host.listPhase == .ready {
            entry = Self.entry(for: host)
        } else if let old, old.name != host.host.name {
            entry = EntitySnapshot.HostEntry(id: old.id, name: host.host.name, sessions: old.sessions)
        } else {
            return
        }
        let changed = snapshot.update(entry)
        if changed { save() }
        if !reindexed.contains(host.id) {
            reindexed.insert(host.id)
            SpotlightIndex.replace(snapshot.host(host.id) ?? entry, logTag: host.logTag)
        } else if changed {
            SpotlightIndex.apply(EntityIndexChange.between(old, entry), logTag: host.logTag)
        }
        if changed { namesMayHaveChanged() }
    }

    /// Siri's parameters follow the names, when they changed: now if the last update is
    /// `shortcutsInterval` ago, else then.
    private func namesMayHaveChanged() {
        guard snapshot.names != shortcutNames, shortcutsTask == nil else { return }
        let clock = ContinuousClock()
        let due = lastShortcutsUpdate.map { $0 + Self.shortcutsInterval } ?? clock.now
        shortcutsTask = Task { [weak self] in
            try? await clock.sleep(until: due)
            guard let self, !Task.isCancelled else { return }
            updateShortcuts()
        }
    }

    private func updateShortcuts() {
        shortcutsTask?.cancel()
        shortcutsTask = nil
        let names = snapshot.names
        guard names != shortcutNames else { return }
        shortcutNames = names
        lastShortcutsUpdate = ContinuousClock.now
        TrikeShortcuts.updateAppShortcutParameters()
        TrikeLog.log("entities", "shortcut parameters updated")
    }

    /// The host's sessions that have tabs (one without cannot be opened), each with its tabs, their
    /// titles without animated marks.
    static func entry(for host: HostModel) -> EntitySnapshot.HostEntry {
        let sessions = host.sessions.compactMap { session -> EntitySnapshot.Session? in
            let tabs = host.windows(in: session.id).map { window in
                EntitySnapshot.Tab(
                    id: window.id, title: EntitySnapshot.Tab.normalizedTitle(window.displayName),
                    program: window.focusedPane?.program?.name)
            }
            return tabs.isEmpty ? nil : EntitySnapshot.Session(id: session.id, label: session.label, tabs: tabs)
        }
        return EntitySnapshot.HostEntry(id: host.id, name: host.host.name, sessions: sessions)
    }
}

/// How the app shows a record (Shortcuts, Spotlight): the app's own "Session" and "Tab" for
/// unnamed ones, and the "Program · Session · Host" line.
extension EntityRecord {
    var displayTitle: String {
        switch id {
        case .host: hostName
        case .session: sessionLabel.flatMap { $0.isEmpty ? nil : $0 } ?? String(localized: "Session")
        case .tab: title ?? String(localized: "Tab")
        }
    }

    var displaySession: String {
        sessionLabel.flatMap { $0.isEmpty ? nil : $0 } ?? String(localized: "Session")
    }

    /// Nothing for a host; "Session · Host" for a session (the kind: its label is the title);
    /// "Program · Session · Host" for a tab (the program only when it adds to the title).
    var displayDetail: String? {
        switch id {
        case .host: return nil
        case .session: return [String(localized: "Session"), hostName].joined(separator: " · ")
        case .tab:
            var parts = [displaySession, hostName]
            if let program, !program.isEmpty, program != title { parts.insert(program, at: 0) }
            return parts.joined(separator: " · ")
        }
    }
}
