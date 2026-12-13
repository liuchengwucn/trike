import AppIntents
import Foundation
import TrikeSession

/// The hosts, sessions and tabs Shortcuts, Siri and Spotlight can open. Their IDs are
/// `EntityID.rawValue`s; their queries read the saved snapshot (`EntityStore.load()`), so they answer
/// while the app is not connected. Their Spotlight items (attributes included) are made in one
/// place, `SpotlightIndex`.

struct HostEntity: IndexedEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Host"
    static let defaultQuery = HostQuery()

    let id: String
    let name: String

    init(_ record: EntityRecord) {
        id = record.id.rawValue
        name = record.displayTitle
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: LocalizedStringResource(stringLiteral: name), image: .init(systemName: "desktopcomputer"))
    }
}

struct SessionEntity: IndexedEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Session"
    static let defaultQuery = SessionQuery()

    let id: String
    let name: String
    /// "Session · Host".
    let detail: String

    init(_ record: EntityRecord) {
        id = record.id.rawValue
        name = record.displayTitle
        detail = record.displayDetail ?? record.hostName
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: LocalizedStringResource(stringLiteral: name), subtitle: LocalizedStringResource(stringLiteral: detail), image: .init(systemName: "rectangle.stack"))
    }
}

struct TabEntity: IndexedEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Tab"
    static let defaultQuery = TabQuery()

    let id: String
    let name: String
    /// "Program · Session · Host".
    let detail: String

    init(_ record: EntityRecord) {
        id = record.id.rawValue
        name = record.displayTitle
        detail = record.displayDetail ?? record.hostName
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: LocalizedStringResource(stringLiteral: name), subtitle: LocalizedStringResource(stringLiteral: detail), image: .init(systemName: "terminal"))
    }
}

/// The records of one kind in the saved snapshot.
private func savedRecords(_ kind: (EntityID) -> Bool) -> [EntityRecord] {
    EntityStore.load().records.filter { kind($0.id) }
}

/// The records with these IDs, in the order asked for (unknown and malformed IDs left out).
private func savedRecords(for identifiers: [String]) -> [EntityRecord] {
    let snapshot = EntityStore.load()
    return identifiers.compactMap { EntityID(rawValue: $0).flatMap(snapshot.record) }
}

private func isHost(_ id: EntityID) -> Bool {
    if case .host = id { true } else { false }
}

private func isSession(_ id: EntityID) -> Bool {
    if case .session = id { true } else { false }
}

private func isTab(_ id: EntityID) -> Bool {
    if case .tab = id { true } else { false }
}

struct HostQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [HostEntity] {
        savedRecords(for: identifiers).filter { isHost($0.id) }.map(HostEntity.init)
    }

    func entities(matching string: String) async throws -> [HostEntity] {
        savedRecords(isHost).filter { $0.matches(string) }.map(HostEntity.init)
    }

    func suggestedEntities() async throws -> [HostEntity] {
        savedRecords(isHost).map(HostEntity.init)
    }
}

struct SessionQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [SessionEntity] {
        savedRecords(for: identifiers).filter { isSession($0.id) }.map(SessionEntity.init)
    }

    func entities(matching string: String) async throws -> [SessionEntity] {
        savedRecords(isSession).filter { $0.matches(string) }.map(SessionEntity.init)
    }

    func suggestedEntities() async throws -> [SessionEntity] {
        savedRecords(isSession).map(SessionEntity.init)
    }
}

struct TabQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [TabEntity] {
        savedRecords(for: identifiers).filter { isTab($0.id) }.map(TabEntity.init)
    }

    func entities(matching string: String) async throws -> [TabEntity] {
        savedRecords(isTab).filter { $0.matches(string) }.map(TabEntity.init)
    }

    func suggestedEntities() async throws -> [TabEntity] {
        savedRecords(isTab).map(TabEntity.init)
    }
}
