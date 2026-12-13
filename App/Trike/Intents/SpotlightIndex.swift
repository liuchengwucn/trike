import CoreSpotlight
import Foundation
import TrikeClient
import TrikeSession
import UniformTypeIdentifiers

/// Hosts, sessions and tabs in Spotlight: one item each, its unique identifier the
/// entity ID (`EntityID.rawValue`), in the host's domain (`domain(for:)`, under `rootDomain`), each
/// associated with its app entity. Tapping one continues `CSSearchableItemActionType` with that
/// identifier, or runs the entity's open intent; either way `AppModel.navigate(to:)` opens it.
///
/// The items live in the app's own index, protected like the device's locked files (`.complete`).
/// Every change goes through one queue, in the order asked for (a deletion never overtakes the
/// indexing it follows). Logs counts and the host's tag only, never a name or title.
@MainActor
enum SpotlightIndex {
    nonisolated static let rootDomain = "trike.entities"

    /// The last queued change; the next one waits for it.
    private static var tail: Task<Void, Never>?

    /// A host's items share this domain, so deleting it deletes them all; deleting `rootDomain`
    /// deletes every host's.
    nonisolated static func domain(for hostID: UUID) -> String {
        "\(rootDomain).\(hostID.uuidString)"
    }

    nonisolated private static func index() -> CSSearchableIndex {
        CSSearchableIndex(name: rootDomain, protectionClass: .complete)
    }

    /// Runs `work` after every change queued before it.
    private static func enqueue(_ work: @escaping @Sendable () async -> Void) {
        guard CSSearchableIndex.isIndexingAvailable() else { return }
        let previous = tail
        tail = Task {
            await previous?.value
            await work()
        }
    }

    /// Replaces every item of the host with `entry`'s (the first sync in a run: whatever an earlier
    /// run left is dropped).
    static func replace(_ entry: EntitySnapshot.HostEntry, logTag: String) {
        let records = entry.records
        let domain = domain(for: entry.id)
        enqueue {
            do {
                let index = index()
                try await index.deleteSearchableItems(withDomainIdentifiers: [domain])
                try await index.indexSearchableItems(records.map(item))
                TrikeLog.log("spotlight", "\(logTag) indexed \(records.count) items")
            } catch {
                TrikeLog.log("spotlight", "\(logTag) indexing failed: \(TrikeLog.describe(error))")
            }
        }
    }

    /// Indexes the new and changed records and deletes the gone ones.
    static func apply(_ change: EntityIndexChange, logTag: String) {
        guard !change.isEmpty else { return }
        let records = change.indexed
        let removed = change.removed.map(\.rawValue)
        enqueue {
            do {
                let index = index()
                if !removed.isEmpty { try await index.deleteSearchableItems(withIdentifiers: removed) }
                if !records.isEmpty { try await index.indexSearchableItems(records.map(item)) }
                TrikeLog.log("spotlight", "\(logTag) updated \(records.count) items, removed \(removed.count)")
            } catch {
                TrikeLog.log("spotlight", "\(logTag) update failed: \(TrikeLog.describe(error))")
            }
        }
    }

    /// Deletes every item of a removed host.
    static func removeHost(_ hostID: UUID) {
        let domain = domain(for: hostID)
        let tag = HostModel.logTag(hostID)
        enqueue {
            do {
                try await index().deleteSearchableItems(withDomainIdentifiers: [domain])
                TrikeLog.log("spotlight", "\(tag) items removed")
            } catch {
                TrikeLog.log("spotlight", "\(tag) removal failed: \(TrikeLog.describe(error))")
            }
        }
    }

    /// Deletes every item (the saved snapshot is empty or unreadable, so nothing says what is in
    /// the index).
    static func removeAll() {
        enqueue {
            do {
                try await index().deleteSearchableItems(withDomainIdentifiers: [rootDomain])
                TrikeLog.log("spotlight", "all items removed")
            } catch {
                TrikeLog.log("spotlight", "removing all items failed: \(TrikeLog.describe(error))")
            }
        }
    }

    /// The record's item: its title, the "Program · Session · Host" line, the names it is found by.
    nonisolated private static func item(_ record: EntityRecord) -> CSSearchableItem {
        let attributes = CSSearchableItemAttributeSet(contentType: .content)
        attributes.title = record.displayTitle
        attributes.displayName = record.displayTitle
        attributes.contentDescription = record.displayDetail
        attributes.keywords = [record.program, record.sessionLabel, record.hostName].compactMap { name in
            name.flatMap { $0.isEmpty ? nil : $0 }
        }
        let item = CSSearchableItem(
            uniqueIdentifier: record.id.rawValue, domainIdentifier: domain(for: record.id.hostID),
            attributeSet: attributes)
        // Kept until the app replaces or deletes it.
        item.expirationDate = .distantFuture
        switch record.id {
        case .host: item.associateAppEntity(HostEntity(record), priority: 1)
        case .session: item.associateAppEntity(SessionEntity(record), priority: 2)
        case .tab: item.associateAppEntity(TabEntity(record), priority: 3)
        }
        return item
    }
}
