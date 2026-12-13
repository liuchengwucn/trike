import SwiftUI
import TrikeSession

// Settings → Appearance: the terminal's colors (the Mac's, or a dark and a light theme
// from the library that follow the phone's appearance), its font and its size.

/// The terminal's look, saved under `appearance.v1` (JSON). Library themes are local: the Mac's
/// colors never change for them.
struct AppearanceSettings: Codable, Equatable, Sendable {
    enum ColorSource: String, Codable, CaseIterable, Sendable {
        /// The block's colors from the stream (the Mac's), as before the library existed.
        case followMac
        /// `darkTheme` or `lightTheme`, as the phone's appearance is.
        case library
    }

    enum TerminalFont: String, Codable, CaseIterable, Sendable {
        case jetBrainsMono
        /// SF Mono.
        case systemMonospaced

        /// Ghostty's `font-family` list: the face, then the bundled Nerd Font symbols (powerline
        /// arrows, icons). Chinese and anything else neither has falls back to the system's fonts.
        var families: [String] {
            switch self {
            case .jetBrainsMono: ["JetBrains Mono", AppearanceSettings.symbolsFamily]
            case .systemMonospaced: [".AppleSystemUIFontMonospaced", AppearanceSettings.symbolsFamily]
            }
        }

        /// The face at `size` points, for previews.
        func font(size: CGFloat, bold: Bool = false) -> Font {
            switch self {
            case .jetBrainsMono:
                .custom(bold ? "JetBrainsMono-Bold" : "JetBrainsMono-Regular", fixedSize: size)
            case .systemMonospaced:
                .system(size: size, weight: bold ? .bold : .regular, design: .monospaced)
            }
        }
    }

    var colors: ColorSource = .followMac
    var darkTheme = ThemeLibrary.defaultDark
    var lightTheme = ThemeLibrary.defaultLight
    var font: TerminalFont = .jetBrainsMono
    /// Points, within `fontSizes`.
    var fontSize = Self.defaultFontSize

    static let defaultsKey = "appearance.v1"
    static let fontSizes: ClosedRange<Int> = 9...20
    static let defaultFontSize = 13
    /// The bundled Nerd Font symbols (`Fonts/SymbolsNerdFontMono-Regular.ttf`).
    static let symbolsFamily = "Symbols Nerd Font Mono"
    /// Its PostScript name, for previews.
    static let symbolsFontName = "SymbolsNFM"

    init() {}

    /// Missing or unknown values (an older or newer app wrote it) take their defaults; the rest
    /// is kept.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let value = try? container.decodeIfPresent(ColorSource.self, forKey: .colors) { colors = value }
        if let value = try? container.decodeIfPresent(String.self, forKey: .darkTheme) { darkTheme = value }
        if let value = try? container.decodeIfPresent(String.self, forKey: .lightTheme) { lightTheme = value }
        if let value = try? container.decodeIfPresent(TerminalFont.self, forKey: .font) { font = value }
        if let value = try? container.decodeIfPresent(Int.self, forKey: .fontSize) { fontSize = Self.clamped(value) }
    }

    static func clamped(_ size: Int) -> Int {
        min(max(size, fontSizes.lowerBound), fontSizes.upperBound)
    }

    static func load(from defaults: UserDefaults) -> AppearanceSettings {
        guard let json = defaults.string(forKey: defaultsKey),
            let settings = try? JSONDecoder().decode(AppearanceSettings.self, from: Data(json.utf8))
        else { return AppearanceSettings() }
        return settings
    }

    func save(to defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(String(decoding: data, as: UTF8.self), forKey: Self.defaultsKey)
    }
}

extension Color {
    /// A theme's `#rrggbb` (theme colors are data, not design values).
    init(themeHex hex: String) {
        let (red, green, blue) = LibraryTheme.rgb(hex)
        self.init(.sRGB, red: red, green: green, blue: blue)
    }
}

// MARK: - The settings page

struct AppearanceSettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                Picker("Terminal Colors", selection: $model.appearance.colors) {
                    Text("Follow Mac").tag(AppearanceSettings.ColorSource.followMac)
                    Text("Theme Library").tag(AppearanceSettings.ColorSource.library)
                }
                .pickerStyle(.segmented)
                .listRowSeparator(.hidden)
                if model.appearance.colors == .library {
                    NavigationLink(value: SettingsView.Route.theme(dark: true)) {
                        ThemeRow(title: "Dark Theme", theme: ThemeLibrary.resolve(model.appearance.darkTheme, dark: true))
                    }
                    NavigationLink(value: SettingsView.Route.theme(dark: false)) {
                        ThemeRow(
                            title: "Light Theme", theme: ThemeLibrary.resolve(model.appearance.lightTheme, dark: false))
                    }
                }
            } header: {
                Text("Colors")
            } footer: {
                if model.appearance.colors == .library {
                    Text("The terminal switches between the two with your phone's appearance. Only this phone shows them: the colors on the Mac don't change.")
                } else {
                    Text("Terminals show the colors they have on the Mac.")
                }
            }
            Section {
                Picker("Font", selection: $model.appearance.font) {
                    Text(verbatim: "JetBrains Mono").tag(AppearanceSettings.TerminalFont.jetBrainsMono)
                    Text("System Monospaced").tag(AppearanceSettings.TerminalFont.systemMonospaced)
                }
                Stepper(value: $model.appearance.fontSize, in: AppearanceSettings.fontSizes) {
                    LabeledContent("Font Size") {
                        Text("\(model.appearance.fontSize) pt")
                            .monospacedDigit()
                    }
                }
                TerminalPreview(
                    font: model.appearance.font, size: model.appearance.fontSize, theme: model.terminalPreviewTheme)
            } header: {
                Text("Font")
            } footer: {
                Text("Pinch a terminal with two fingers to change the size there too.")
            }
        }
        .navigationTitle("Appearance")
        .navigationBarTitleDisplayMode(.inline)
        .animation(.snappy, value: model.appearance.colors)
    }
}

/// A theme picker's row on the settings page: the title, then the chosen theme's name and swatches.
private struct ThemeRow: View {
    let title: LocalizedStringKey
    let theme: LibraryTheme?
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        LabeledContent {
            if let theme {
                HStack(spacing: Tokens.Space.s) {
                    Text(verbatim: theme.name)
                        .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                    ThemeChip(theme: theme)
                }
            }
        } label: {
            Text(title)
        }
    }
}

/// A theme's background with its foreground's "Aa", small, for a settings row.
private struct ThemeChip: View {
    let theme: LibraryTheme

    var body: some View {
        Text(verbatim: "Aa")
            .font(Tokens.Font.detail.weight(.semibold))
            .foregroundStyle(Color(themeHex: theme.foreground))
            .frame(width: Tokens.Size.themeChip, height: Tokens.Size.themeChip)
            .background(
                Color(themeHex: theme.background),
                in: RoundedRectangle(cornerRadius: Tokens.Radius.key, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: Tokens.Radius.key, style: .continuous)
                    .strokeBorder(Tokens.Palette.line, lineWidth: Tokens.Size.hairline)
            }
            .accessibilityHidden(true)
    }
}

/// A few lines in the terminal's font and size, on the colors the terminal shows now.
private struct TerminalPreview: View {
    let font: AppearanceSettings.TerminalFont
    let size: Int
    /// Nil: the Mac's colors are not known yet (Ghostty's default dark).
    let theme: RexTheme?

    var body: some View {
        let points = CGFloat(size)
        let regular = font.font(size: points)
        // A Nerd Font glyph (the git branch) comes from the bundled symbols font, as in the terminal.
        // The lines are a font specimen, not UI text: never translated; the CJK word shows the
        // double-width fallback in every language.
        let symbols = Font.custom(AppearanceSettings.symbolsFontName, fixedSize: points)
        VStack(alignment: .leading, spacing: 0) {
            Text(line(("~/trike ", color(4), nil), ("\u{E0A0}", color(5), symbols), (" main", color(5), nil)))
            Text(line(("$ ", color(2), nil), ("echo \"Hello, 世界\"", ink, nil)))
            Text(line(("Hello, 世界", ink, nil)))
            Text(
                line(
                    ("-> != => ", color(6), nil), ("bold", ink, font.font(size: points, bold: true)),
                    (" 0O1lI", color(3), nil)))
        }
        .font(regular)
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Tokens.Space.m)
        .background(paper, in: RoundedRectangle(cornerRadius: Tokens.Radius.card, style: .continuous))
        .listRowInsets(EdgeInsets(top: Tokens.Space.s, leading: Tokens.Space.l, bottom: Tokens.Space.l, trailing: Tokens.Space.l))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Preview"))
    }

    private var paper: Color {
        theme?.background.map { Color(themeHex: $0) } ?? Tokens.Palette.terminalFallback
    }

    private var ink: Color {
        theme?.foreground.map { Color(themeHex: $0) } ?? Tokens.Palette.terminalFallbackInk
    }

    /// Palette color `index`, else the foreground.
    private func color(_ index: Int) -> Color {
        theme?.palette[index].map { Color(themeHex: $0) } ?? ink
    }

    /// One line from runs of text, each in its color (and its own font, else the line's).
    private func line(_ runs: (String, Color, Font?)...) -> AttributedString {
        var line = AttributedString()
        for (text, color, font) in runs {
            var run = AttributedString(text)
            run.foregroundColor = color
            if let font { run.font = font }
            line += run
        }
        return line
    }
}

// MARK: - Theme gallery

/// Settings → Appearance → Dark Theme / Light Theme: every bundled theme as a card ("Aa" and the
/// cursor on its background, the eight-color swatch row), the themes of the picker's kind first; a
/// filter; the chosen one outlined in `accent`. A tap chooses (the terminal changes at once).
struct ThemeGallery: View {
    let dark: Bool
    @Environment(AppModel.self) private var model
    @State private var filter = ""

    var body: some View {
        let chosen = dark ? model.appearance.darkTheme : model.appearance.lightTheme
        let current = ThemeLibrary.resolve(chosen, dark: dark)?.name
        let shown = ThemeLibrary.all.filter { filter.isEmpty || $0.name.localizedStandardContains(filter) }
        let sameKind = shown.filter { $0.isDark == dark }
        let otherKind = shown.filter { $0.isDark != dark }
        ScrollView {
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: Tokens.Size.themeCard), spacing: Tokens.Space.m)],
                alignment: .leading, spacing: Tokens.Space.l
            ) {
                section(dark ? "Dark" : "Light", themes: sameKind, current: current)
                section(dark ? "Light" : "Dark", themes: otherKind, current: current)
            }
            .padding(.horizontal, Tokens.Space.l)
            .padding(.bottom, Tokens.Space.xl)
            if shown.isEmpty {
                ContentUnavailableView.search(text: filter)
            }
        }
        .background(Tokens.Palette.page)
        .searchable(text: $filter, prompt: Text("Filter Themes"))
        .navigationTitle(dark ? "Dark Theme" : "Light Theme")
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private func section(_ title: LocalizedStringKey, themes: [LibraryTheme], current: String?) -> some View {
        if !themes.isEmpty {
            Section {
                ForEach(themes) { theme in
                    ThemeCard(theme: theme, chosen: theme.name == current) { choose(theme) }
                }
            } header: {
                Text(title)
                    .font(Tokens.Font.group)
                    .foregroundStyle(Tokens.Palette.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, Tokens.Space.m)
                    .accessibilityAddTraits(.isHeader)
            }
        }
    }

    private func choose(_ theme: LibraryTheme) {
        if dark {
            model.appearance.darkTheme = theme.name
        } else {
            model.appearance.lightTheme = theme.name
        }
    }
}

/// One theme: a plate in its background with "Aa" in its foreground, a "~/" in its selection
/// colors and the cursor; the eight ANSI colors below; the name under the plate.
private struct ThemeCard: View {
    let theme: LibraryTheme
    let chosen: Bool
    let choose: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Tokens.Radius.card, style: .continuous)
        Button(action: choose) {
            VStack(spacing: Tokens.Space.s) {
                VStack(alignment: .leading, spacing: Tokens.Space.m) {
                    HStack(spacing: Tokens.Space.s) {
                        Text(verbatim: "Aa")
                            .font(Tokens.Font.title)
                            .foregroundStyle(foreground)
                        Spacer(minLength: 0)
                        Text(verbatim: "~/")
                            .font(Tokens.Font.mono.weight(.semibold))
                            .foregroundStyle(hex(theme.selectionForeground) ?? foreground)
                            .padding(.horizontal, Tokens.Space.xs)
                            .padding(.vertical, Tokens.Space.xs / 2)
                            .background(
                                hex(theme.selectionBackground) ?? foreground.opacity(0.2),
                                in: RoundedRectangle(cornerRadius: Tokens.Radius.hintPane, style: .continuous))
                        RoundedRectangle(cornerRadius: Tokens.Radius.hintPane, style: .continuous)
                            .fill(hex(theme.colors.cursor) ?? foreground)
                            .frame(width: Tokens.Size.themeCursorWidth, height: Tokens.Size.themeCursorHeight)
                    }
                    SwatchRow(colors: theme.swatches.map { Color(themeHex: $0) }, rim: background)
                }
                .padding(Tokens.Space.m)
                .background(background, in: shape)
                .overlay {
                    shape.strokeBorder(
                        chosen ? Tokens.Palette.accent : Tokens.Palette.line,
                        lineWidth: chosen ? Tokens.Size.currentOutline : Tokens.Size.hairline)
                }
                .padding(chosen ? 0 : Tokens.Size.currentOutline - Tokens.Size.hairline)
                Text(verbatim: theme.name)
                    .font(Tokens.Font.detail.weight(chosen ? .semibold : .regular))
                    .foregroundStyle(chosen ? Tokens.Palette.ink : Tokens.Palette.muted)
                    .lineLimit(1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: theme.name))
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }

    private var background: Color { Color(themeHex: theme.background) }
    private var foreground: Color { Color(themeHex: theme.foreground) }

    private func hex(_ value: String?) -> Color? {
        value.map { Color(themeHex: $0) }
    }
}

/// The swatch dots, overlapping a little, each ringed in the plate's color.
private struct SwatchRow: View {
    let colors: [Color]
    let rim: Color

    var body: some View {
        HStack(spacing: -Tokens.Size.swatchOverlap) {
            ForEach(colors.indices, id: \.self) { index in
                Circle()
                    .fill(colors[index])
                    .frame(width: Tokens.Size.swatch, height: Tokens.Size.swatch)
                    .overlay { Circle().strokeBorder(rim, lineWidth: Tokens.Size.badgeRing) }
            }
        }
        .accessibilityHidden(true)
    }
}
