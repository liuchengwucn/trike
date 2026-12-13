import Foundation
import Testing
import TrikeProtocol
import TrikeSession

@Test func gridSizeFromSizeResultAndResizeArgs() {
    let size = GridSize(sizeResult: ["columns": 215, "rows": 67, "cell_width_px": 14, "cell_height_px": 28])
    #expect(size == GridSize(columns: 215, rows: 67, cellWidthPx: 14, cellHeightPx: 28))
    #expect(size?.resizeArgs == ["columns": 215, "rows": 67, "cell_width_px": 14, "cell_height_px": 28])
    // Unknown cell size: left out.
    #expect(GridSize(columns: 80, rows: 24).resizeArgs == ["columns": 80, "rows": 24])
    #expect(GridSize(sizeResult: ["rows": 24]) == nil)
}

@Test func themeMessageIsNormalized() {
    let message: JSONValue = [
        "type": "theme", "foreground": "D6DEEB", "background": "#011627", "cursor": "",
        "palette": ["1=#ef5350", "2=00FF00", "300=#000000", "bad"], "scheme": "dark",
    ]
    #expect(
        RexTheme(message: message)
            == RexTheme(
                foreground: "#d6deeb", background: "#011627", cursor: nil, palette: [1: "#ef5350", 2: "#00ff00"],
                scheme: "dark"))
}

@Test func themeToSetThemeArgsAndBack() throws {
    let theme = RexTheme(
        foreground: "#d6deeb", background: "#011627", palette: [12: "#82aaff", 1: "#ef5350"], scheme: "dark")
    let args = theme.setThemeArgs
    #expect(
        args == [
            "foreground": "#d6deeb", "background": "#011627", "palette": ["1=#ef5350", "12=#82aaff"], "scheme": "dark",
        ])  // no cursor: left out
    #expect(RexTheme(message: args) == theme)
    #expect(RexTheme().setThemeArgs == [:])  // an empty palette is left out too

    // Persisted by the app as JSON.
    let decoded = try JSONDecoder().decode(RexTheme.self, from: JSONEncoder().encode(theme))
    #expect(decoded == theme)
}
