import Foundation
import TrikeSession

// The bundled terminal color themes: Ghostty theme files from iTerm2-Color-Schemes
// (`Settings/Themes/<name>.theme`, sources in `Licenses/LICENSES.md`), parsed by `LibraryTheme`.

/// The bundled themes, read once from the app bundle (`*.theme`).
enum ThemeLibrary {
    /// The choices before the user makes one.
    static let defaultDark = "Catppuccin Mocha"
    static let defaultLight = "Catppuccin Latte"

    /// Every bundled theme, by name.
    static let all: [LibraryTheme] = {
        let urls = Bundle.main.urls(forResourcesWithExtension: "theme", subdirectory: nil) ?? []
        return urls.compactMap { url -> LibraryTheme? in
            guard let contents = try? String(contentsOf: url, encoding: .utf8) else { return nil }
            return LibraryTheme(name: url.deletingPathExtension().lastPathComponent, contents: contents)
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }()

    static func theme(named name: String) -> LibraryTheme? {
        all.first { $0.name == name }
    }

    /// The theme for one appearance: the chosen one, else the default for it (a theme that is no
    /// longer bundled), else any of the right kind.
    static func resolve(_ name: String, dark: Bool) -> LibraryTheme? {
        theme(named: name) ?? theme(named: dark ? defaultDark : defaultLight) ?? all.first { $0.isDark == dark }
    }
}
