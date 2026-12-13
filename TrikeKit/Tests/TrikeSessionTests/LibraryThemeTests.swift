import Testing

@testable import TrikeSession

private let mocha = """
    palette = 0=#45475a
    palette = 1=#f38ba8
    palette = 2=#a6e3a1
    palette = 3=#f9e2af
    palette = 4=#89b4fa
    palette = 5=#f5c2e7
    palette = 6=#94e2d5
    palette = 7=#bac2de
    palette = 15=#a6adc8
    background = #1e1e2e
    foreground = #cdd6f4
    cursor-color = #f5e0dc
    cursor-text = #1e1e2e
    selection-background = #f5e0dc
    selection-foreground = #1e1e2e
    """

@Test func parsesAGhosttyTheme() throws {
    let theme = try #require(LibraryTheme(name: "Catppuccin Mocha", contents: mocha))
    #expect(theme.name == "Catppuccin Mocha")
    #expect(theme.id == "Catppuccin Mocha")
    #expect(theme.background == "#1e1e2e")
    #expect(theme.foreground == "#cdd6f4")
    #expect(theme.colors.background == "#1e1e2e")
    #expect(theme.colors.foreground == "#cdd6f4")
    #expect(theme.colors.cursor == "#f5e0dc")
    #expect(theme.cursorText == "#1e1e2e")
    #expect(theme.selectionBackground == "#f5e0dc")
    #expect(theme.selectionForeground == "#1e1e2e")
    #expect(theme.colors.palette.count == 9)
    #expect(theme.colors.palette[15] == "#a6adc8")
    #expect(theme.isDark)
    #expect(theme.swatches == ["#f38ba8", "#a6e3a1", "#f9e2af", "#89b4fa", "#f5c2e7", "#94e2d5", "#45475a", "#bac2de"])
}

@Test func crlfLinesParseLikeLF() throws {
    let crlf = mocha.split(separator: "\n").joined(separator: "\r\n") + "\r\n"
    let theme = try #require(LibraryTheme(name: "CRLF", contents: crlf))
    let lf = try #require(LibraryTheme(name: "CRLF", contents: mocha))
    #expect(theme == lf)
}

@Test func colorsWithoutHashAndInUppercaseAreNormalized() throws {
    let theme = try #require(
        LibraryTheme(
            name: "Bare",
            contents: "background = F7F7F7\nforeground = 000000\npalette = 4 = 325CC0\ncursor-color=007acc\n"))
    #expect(theme.background == "#f7f7f7")
    #expect(theme.foreground == "#000000")
    #expect(theme.colors.palette[4] == "#325cc0")
    #expect(theme.colors.cursor == "#007acc")
    #expect(!theme.isDark)
}

@Test func badPaletteEntriesAndColorsAreSkipped() throws {
    let contents = """
        background = #000000
        foreground = #ffffff
        palette = 256=#ff0000
        palette = -1=#ff0000
        palette = x=#ff0000
        palette = 3=#12345
        palette = 2
        palette = 1=#00ff00
        cursor-color = red
        """
    let theme = try #require(LibraryTheme(name: "Bad", contents: contents))
    #expect(theme.colors.palette == [1: "#00ff00"])
    #expect(theme.colors.cursor == nil)
    #expect(theme.swatches == ["#00ff00"])
}

@Test func missingBackgroundOrForegroundIsNoTheme() {
    #expect(LibraryTheme(name: "NoBackground", contents: "foreground = #ffffff\npalette = 0=#000000") == nil)
    #expect(LibraryTheme(name: "NoForeground", contents: "background = #000000") == nil)
    #expect(LibraryTheme(name: "BadBackground", contents: "background = black\nforeground = #ffffff") == nil)
    #expect(LibraryTheme(name: "Empty", contents: "") == nil)
}

@Test func commentsBlankLinesAndOtherKeysAreIgnored() throws {
    let contents = """
        # A theme
          # indented comment
        background = #fdf6e3

        font-family = Menlo
        foreground = #657b83
        palette = 0=#073642
        not a setting
        """
    let theme = try #require(LibraryTheme(name: "Solarized Light", contents: contents))
    #expect(theme.background == "#fdf6e3")
    #expect(theme.foreground == "#657b83")
    #expect(theme.colors.palette == [0: "#073642"])
    #expect(!theme.isDark)
}

@Test func luminanceAndRGB() {
    #expect(abs(LibraryTheme.luminance("#ffffff") - 1) < 1e-9)
    #expect(LibraryTheme.luminance("#000000") == 0)
    #expect(LibraryTheme.luminance("nonsense") == 0)
    let (red, green, blue) = LibraryTheme.rgb("FF8000")
    #expect(red == 1)
    #expect(abs(green - 128.0 / 255) < 1e-9)
    #expect(blue == 0)
}
