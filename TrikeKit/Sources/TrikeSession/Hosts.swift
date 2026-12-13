import Foundation
import TrikeClient

/// How the app reaches a host: the phone's own network (including the system Tailscale VPN), or
/// the in-app tailnet node.
public enum HostRoute: String, Sendable, Codable, Hashable {
    case system, tailnet
}

/// One Rex server the app knows. Holds no secrets, so it is stored as plain JSON.
public struct Host: Sendable, Codable, Hashable, Identifiable {
    public var id: UUID
    public var name: String
    /// As typed; `ServerEndpoint(address)` must parse.
    public var address: String
    public var route: HostRoute
    /// False after a manual disconnect: the host is shown but not kept connected.
    public var monitored: Bool

    public init(id: UUID = UUID(), name: String, address: String, route: HostRoute = .system, monitored: Bool = true) {
        self.id = id
        self.name = name
        self.address = address
        self.route = route
        self.monitored = monitored
    }
}

/// The small part of `UserDefaults` the host store needs (the app conforms `UserDefaults`; tests
/// use a dictionary).
public protocol KeyValueBox: AnyObject {
    func string(forKey: String) -> String?
    func set(_ value: Any?, forKey: String)
}

/// Loads and saves the host list as JSON under `hosts.v1`.
public struct HostStore: Sendable {
    public static let key = "hosts.v1"
    /// Older versions' single server address. Migrated once into the first host and then left in
    /// place.
    public static let legacyEndpointKey = "serverEndpoint"

    /// The saved hosts. When none were ever saved and the old single endpoint parses, returns one
    /// host made from it and saves the list at once, so the migration happens only once. Invalid
    /// JSON is `[]`.
    public static func load(from defaults: KeyValueBox) -> [Host] {
        if let json = defaults.string(forKey: key) {
            return (try? JSONDecoder().decode([Host].self, from: Data(json.utf8))) ?? []
        }
        guard let legacy = defaults.string(forKey: legacyEndpointKey)?.trimmingCharacters(in: .whitespacesAndNewlines),
            !legacy.isEmpty, (try? ServerEndpoint(legacy)) != nil
        else { return [] }
        let hosts = [Host(name: "Mac", address: legacy, route: .system, monitored: true)]
        save(hosts, to: defaults)
        return hosts
    }

    public static func save(_ hosts: [Host], to defaults: KeyValueBox) {
        guard let data = try? JSONEncoder().encode(hosts) else { return }
        defaults.set(String(decoding: data, as: UTF8.self), forKey: key)
    }
}
