import Foundation
import Testing

@testable import TrikeSession

private let hostID = UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!

private func entry(
    name: String = "Mac", sessions: [EntitySnapshot.Session] = []
) -> EntitySnapshot.HostEntry {
    EntitySnapshot.HostEntry(id: hostID, name: name, sessions: sessions)
}

private func session(_ id: String, _ label: String, _ tabs: [EntitySnapshot.Tab]) -> EntitySnapshot.Session {
    EntitySnapshot.Session(id: id, label: label, tabs: tabs)
}

private func tab(_ id: String, _ title: String?, _ program: String? = nil) -> EntitySnapshot.Tab {
    EntitySnapshot.Tab(id: id, title: title, program: program)
}

@Test func entityIDsRoundTrip() {
    let ids: [EntityID] = [
        .host(hostID),
        .session(host: hostID, session: "s1"),
        .tab(host: hostID, session: "s1", window: "w1"),
        .tab(host: hostID, session: "a|b", window: "100%|x%7C"),
    ]
    for id in ids {
        #expect(EntityID(rawValue: id.rawValue) == id)
    }
    #expect(EntityID.session(host: hostID, session: "s1").rawValue == "\(hostID.uuidString)|s1")
    #expect(EntityID.tab(host: hostID, session: "a|b", window: "w").rawValue == "\(hostID.uuidString)|a%7Cb|w")
    #expect(EntityID.tab(host: hostID, session: "s", window: "w").hostID == hostID)
    #expect(EntityID.tab(host: hostID, session: "s", window: "w").sessionID == "s")
    #expect(EntityID.host(hostID).sessionID == nil)
}

@Test func malformedEntityIDsAreNil() {
    let host = hostID.uuidString
    for raw in ["", "not-a-uuid", "not-a-uuid|s", "\(host)|", "\(host)||w", "\(host)|s|", "\(host)|s|w|x", "\(host)|%zz"] {
        #expect(EntityID(rawValue: raw) == nil, "\(raw)")
    }
}

@Test func snapshotUpdateRemoveKeep() throws {
    var snapshot = EntitySnapshot()
    let added = snapshot.update(entry())
    let again = snapshot.update(entry())
    let renamed = snapshot.update(entry(name: "Studio"))
    #expect(added)
    #expect(!again)  // unchanged
    #expect(renamed)
    #expect(snapshot.hosts.count == 1)
    #expect(snapshot.host(hostID)?.name == "Studio")

    let other = UUID()
    snapshot.update(EntitySnapshot.HostEntry(id: other, name: "Mini", sessions: []))
    #expect(snapshot.hosts.map(\.id) == [hostID, other])
    let dropped = snapshot.keep(hosts: [other, UUID()])
    #expect(dropped == [hostID])
    #expect(snapshot.hosts.map(\.id) == [other])
    let removed = snapshot.remove(host: other)
    let removedAgain = snapshot.remove(host: other)
    #expect(removed)
    #expect(!removedAgain)
    #expect(snapshot.hosts.isEmpty)

    // Codable round trip.
    snapshot.update(entry(sessions: [session("s1", "api", [tab("w1", "claude", "claude"), tab("w2", nil)])]))
    let data = try JSONEncoder().encode(snapshot)
    #expect(try JSONDecoder().decode(EntitySnapshot.self, from: data) == snapshot)
}

@Test func recordsAndLookup() {
    var snapshot = EntitySnapshot()
    snapshot.update(entry(sessions: [session("s1", "api", [tab("w1", "fix login", "claude")]), session("s2", "", [])]))
    #expect(
        snapshot.records.map(\.id) == [
            .host(hostID), .session(host: hostID, session: "s1"), .tab(host: hostID, session: "s1", window: "w1"),
            .session(host: hostID, session: "s2"),
        ])
    let record = snapshot.record(.tab(host: hostID, session: "s1", window: "w1"))
    #expect(record?.title == "fix login")
    #expect(record?.program == "claude")
    #expect(record?.sessionLabel == "api")
    #expect(record?.hostName == "Mac")
    #expect(snapshot.record(.tab(host: hostID, session: "s1", window: "gone")) == nil)
    #expect(snapshot.record(.host(UUID())) == nil)
}

@Test func recordMatching() {
    let record = EntityRecord(
        id: .tab(host: hostID, session: "s", window: "w"), title: "Café build", program: "npm", sessionLabel: "web",
        hostName: "Studio")
    #expect(record.matches(""))
    #expect(record.matches("  "))
    #expect(record.matches("cafe"))
    #expect(record.matches("NPM"))
    #expect(record.matches(" web "))
    #expect(record.matches("stud"))
    #expect(!record.matches("vim"))
    let untitled = EntityRecord(id: .host(hostID), title: nil, program: nil, sessionLabel: nil, hostName: "Mac")
    #expect(untitled.matches("mac"))
    #expect(!untitled.matches("tab"))
}

@Test func indexChangeAddsChangesAndRemoves() {
    let old = entry(sessions: [
        session("s1", "api", [tab("w1", "claude", "claude"), tab("w2", "vim", "vim")]),
        session("s2", "web", [tab("w3", "npm", "node")]),
    ])
    // w1's title changed, w2 is gone, s2 (and w3) gone, s3 is new.
    let new = entry(sessions: [
        session("s1", "api", [tab("w1", "claude: tests", "claude")]),
        session("s3", "docs", [tab("w4", nil)]),
    ])
    let change = EntityIndexChange.between(old, new)
    #expect(
        change.indexed.map(\.id) == [
            .tab(host: hostID, session: "s1", window: "w1"), .session(host: hostID, session: "s3"),
            .tab(host: hostID, session: "s3", window: "w4"),
        ])
    #expect(
        change.removed == [
            .tab(host: hostID, session: "s1", window: "w2"), .session(host: hostID, session: "s2"),
            .tab(host: hostID, session: "s2", window: "w3"),
        ])
    #expect(EntityIndexChange.between(new, new).isEmpty)
}

@Test func indexChangeForRenamesAndWholeHosts() {
    let old = entry(sessions: [session("s1", "api", [tab("w1", "claude")])])
    // A renamed host shows differently everywhere: every record again, nothing removed.
    let renamed = EntityIndexChange.between(old, entry(name: "Studio", sessions: old.sessions))
    #expect(renamed.indexed.count == 3)
    #expect(renamed.removed.isEmpty)
    // A renamed session: the session and its tabs.
    let relabeled = EntityIndexChange.between(old, entry(sessions: [session("s1", "backend", [tab("w1", "claude")])]))
    #expect(
        relabeled.indexed.map(\.id) == [
            .session(host: hostID, session: "s1"), .tab(host: hostID, session: "s1", window: "w1"),
        ])
    #expect(EntityIndexChange.between(nil, old).indexed.count == 3)
    #expect(EntityIndexChange.between(old, nil).removed.count == 3)
    #expect(EntityIndexChange.between(old, nil).indexed.isEmpty)
}

@Test func normalizedTitlesDropAnimatedMarks() {
    typealias Tab = EntitySnapshot.Tab
    #expect(Tab.normalizedTitle(nil) == nil)
    #expect(Tab.normalizedTitle("") == nil)
    #expect(Tab.normalizedTitle("   ") == nil)
    #expect(Tab.normalizedTitle("⠋ Fix login") == "Fix login")
    #expect(Tab.normalizedTitle("⠙⠹ Fix login") == "Fix login")
    #expect(Tab.normalizedTitle("✳ Fix login") == "Fix login")
    #expect(Tab.normalizedTitle("✻Fix login") == "Fix login")
    #expect(Tab.normalizedTitle("· Fix login") == "Fix login")
    #expect(Tab.normalizedTitle("• ● ○ ◐ ◑ ◒ ◓ ⏺ Fix login") == "Fix login")
    #expect(Tab.normalizedTitle("🚀 deploy ") == "deploy")
    #expect(Tab.normalizedTitle("^ caret") == "caret")  // a modifier symbol
    #expect(Tab.normalizedTitle("✳") == nil)
    // Only at the start; letters, digits and punctuation stay.
    #expect(Tab.normalizedTitle("Fix ✳ login ⠋") == "Fix ✳ login ⠋")
    #expect(Tab.normalizedTitle("~/Projects") == "~/Projects")
    #expect(Tab.normalizedTitle("(build) ✳") == "(build) ✳")
    #expect(Tab.normalizedTitle("统计") == "统计")
}

@Test func programOnlyChangesAreNoUpdate() {
    var snapshot = EntitySnapshot()
    snapshot.update(entry(sessions: [session("s1", "api", [tab("w1", "fix", "zsh")])]))
    let programOnly = snapshot.update(entry(sessions: [session("s1", "api", [tab("w1", "fix", "git")])]))
    #expect(!programOnly)
    #expect(snapshot.host(hostID)?.sessions.first?.tabs.first?.program == "zsh")  // kept as it was
    let before = snapshot.names
    let retitled = snapshot.update(entry(sessions: [session("s1", "api", [tab("w1", "fix tests", "git")])]))
    #expect(retitled)
    #expect(snapshot.host(hostID)?.sessions.first?.tabs.first?.program == "git")
    #expect(snapshot.names != before)
    #expect(snapshot.names.allSatisfy { $0.program == nil })
}
