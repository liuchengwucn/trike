import AppIntents
import Foundation
import TrikeSession

/// What an intent or a Spotlight result opens: a host (the home, unfolded to it), a session (its
/// first tab), a tab, or a tab's changes view.
struct NavigationTarget: Equatable, Sendable {
    let entity: EntityID
    /// For a tab: its changes view over it (`FileBrowser.Start.changes`).
    var changes = false
}

/// Hands intents' and search results' targets to the app model. An intent can run before the
/// model exists (a cold launch); its target then waits here until `AppModel.init` takes it.
@MainActor
enum NavigationInbox {
    static weak var model: AppModel?
    private static var pending: NavigationTarget?

    static func open(_ target: NavigationTarget) {
        if let model {
            model.navigate(to: target)
        } else {
            pending = target
        }
    }

    /// The model is ready: it takes what arrived before it.
    static func attach(_ model: AppModel) {
        self.model = model
        if let target = pending {
            pending = nil
            model.navigate(to: target)
        }
    }
}

/// The entity's ID, or a "not found" error for one the app cannot read (another version's).
private func entityID(_ raw: String) throws -> EntityID {
    guard let id = EntityID(rawValue: raw) else { throw OpenError.notFound }
    return id
}

enum OpenError: Error, CustomLocalizedStringResourceConvertible {
    case notFound

    var localizedStringResource: LocalizedStringResource {
        "Trike doesn't know this item anymore."
    }
}

// Every intent only opens the app and goes somewhere: nothing is sent to a host.

struct OpenHostIntent: OpenIntent {
    static let title: LocalizedStringResource = "Open Host"
    static let description = IntentDescription("Shows a host's sessions in Trike.")
    static let openAppWhenRun = true

    @Parameter(title: "Host", requestValueDialog: "Which host?")
    var target: HostEntity

    @MainActor
    func perform() async throws -> some IntentResult {
        NavigationInbox.open(NavigationTarget(entity: try entityID(target.id)))
        return .result()
    }
}

struct OpenSessionIntent: OpenIntent {
    static let title: LocalizedStringResource = "Open Session"
    static let description = IntentDescription("Opens a session's first tab in Trike.")
    static let openAppWhenRun = true

    @Parameter(title: "Session", requestValueDialog: "Which session?")
    var target: SessionEntity

    @MainActor
    func perform() async throws -> some IntentResult {
        NavigationInbox.open(NavigationTarget(entity: try entityID(target.id)))
        return .result()
    }
}

struct OpenTabIntent: OpenIntent {
    static let title: LocalizedStringResource = "Open Tab"
    static let description = IntentDescription("Opens a tab in Trike.")
    static let openAppWhenRun = true

    @Parameter(title: "Tab", requestValueDialog: "Which tab?")
    var target: TabEntity

    @MainActor
    func perform() async throws -> some IntentResult {
        NavigationInbox.open(NavigationTarget(entity: try entityID(target.id)))
        return .result()
    }
}

struct OpenChangesIntent: AppIntent {
    static let title: LocalizedStringResource = "Show Changes"
    static let description = IntentDescription("Opens a tab in Trike with the git changes of its folder.")
    static let openAppWhenRun = true

    @Parameter(title: "Tab", requestValueDialog: "Which tab?")
    var target: TabEntity

    @MainActor
    func perform() async throws -> some IntentResult {
        NavigationInbox.open(NavigationTarget(entity: try entityID(target.id), changes: true))
        return .result()
    }
}
