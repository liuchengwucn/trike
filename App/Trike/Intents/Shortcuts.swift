import AppIntents

/// The intents Siri, Spotlight and the Action button offer without setup. The phrases are
/// localized in `AppShortcuts.xcstrings` (keys with `${applicationName}` and `${target}`); the
/// short titles in `Localizable.xcstrings`. `updateAppShortcutParameters()` runs after each change
/// of the saved entities (`EntityStore`), so Siri knows the current tab names.
struct TrikeShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: OpenTabIntent(),
            phrases: [
                "Open \(\.$target) in \(.applicationName)",
                "Open a tab in \(.applicationName)",
            ],
            shortTitle: "Open Tab",
            systemImageName: "terminal"
        )
        AppShortcut(
            intent: OpenChangesIntent(),
            phrases: [
                "Show changes in \(.applicationName)",
                "Show changes of \(\.$target) in \(.applicationName)",
            ],
            shortTitle: "Show Changes",
            systemImageName: "arrow.triangle.branch"
        )
        AppShortcut(
            intent: OpenSessionIntent(),
            phrases: [
                "Open session \(\.$target) in \(.applicationName)",
                "Open a session in \(.applicationName)",
            ],
            shortTitle: "Open Session",
            systemImageName: "rectangle.stack"
        )
        AppShortcut(
            intent: OpenHostIntent(),
            phrases: [
                "Show host \(\.$target) in \(.applicationName)",
                "Show a host in \(.applicationName)",
            ],
            shortTitle: "Open Host",
            systemImageName: "desktopcomputer"
        )
    }
}
