import Foundation

/// A terminal color theme in Ghostty's theme format (the app bundles about twenty from
/// iTerm2-Color-Schemes). Pure: the app reads the files and shows the colors on the
/// phone only; a library theme never goes to the server (`set_theme`).
public struct LibraryTheme: Identifiable, Equatable, Sendable {
    /// The file's base name, which is also what the settings keep.
    public let name: String
    /// Foreground, background, cursor and the palette, normalized to `#rrggbb`.
    public let colors: RexTheme
    /// `colors.background` and `colors.foreground`, which every library theme has.
    public let background: String
    public let foreground: String
    public let cursorText: String?
    public let selectionBackground: String?
    public let selectionForeground: String?

    public var id: String { name }

    /// The background reads dark (relative luminance under one half).
    public var isDark: Bool {
        Self.luminance(background) < 0.5
    }

    /// The swatch row of a theme card: palette colors 1…6 (red to cyan), then 0 and 7 (black and
    /// white), as terminals show the eight ANSI colors. Colors the theme leaves out are skipped.
    public var swatches: [String] {
        [1, 2, 3, 4, 5, 6, 0, 7].compactMap { colors.palette[$0] }
    }

    /// Parses a Ghostty theme: `palette = N=#rrggbb`, `background`, `foreground`, `cursor-color`,
    /// `cursor-text`, `selection-background` and `selection-foreground`, one `key = value` a line
    /// (LF or CRLF). Comments (`#` first on the line), blank lines and other keys are skipped; a
    /// color that is not `rrggbb` (with or without `#`) and a palette index outside 0…255 are left
    /// out. Nil without a background or a foreground.
    public init?(name: String, contents: String) {
        var values: [String: String] = [:]
        var palette: [Int: String] = [:]
        for line in contents.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            let parts = trimmed.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let key = parts[0].trimmingCharacters(in: .whitespaces)
            let value = parts[1].trimmingCharacters(in: .whitespaces)
            if key == "palette" {
                let entry = value.split(separator: "=", maxSplits: 1)
                guard entry.count == 2, let index = Int(entry[0].trimmingCharacters(in: .whitespaces)),
                    (0...255).contains(index),
                    let color = RexTheme.normalize(entry[1].trimmingCharacters(in: .whitespaces))
                else { continue }
                palette[index] = color
            } else if let color = RexTheme.normalize(value) {
                values[key] = color
            }
        }
        guard let background = values["background"], let foreground = values["foreground"] else { return nil }
        self.name = name
        self.background = background
        self.foreground = foreground
        colors = RexTheme(
            foreground: foreground, background: background, cursor: values["cursor-color"], palette: palette)
        cursorText = values["cursor-text"]
        selectionBackground = values["selection-background"]
        selectionForeground = values["selection-foreground"]
    }

    /// The relative luminance of `#rrggbb` (sRGB weights, as the terminal page uses for its paper).
    public static func luminance(_ hex: String) -> Double {
        let (red, green, blue) = rgb(hex)
        return 0.2126 * red + 0.7152 * green + 0.0722 * blue
    }

    /// `#rrggbb` (or `rrggbb`) as three 0…1 components; black for anything else.
    public static func rgb(_ hex: String) -> (Double, Double, Double) {
        guard let normalized = RexTheme.normalize(hex), let value = UInt32(normalized.dropFirst(), radix: 16) else {
            return (0, 0, 0)
        }
        return (
            Double((value >> 16) & 0xFF) / 255, Double((value >> 8) & 0xFF) / 255, Double(value & 0xFF) / 255
        )
    }
}
