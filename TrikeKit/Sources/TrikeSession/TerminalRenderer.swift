import TrikeProtocol

/// The terminal view, as `BlockSession` sees it. The app implements it with libghostty
/// (`GhosttyBridge`); swapping the renderer (e.g. for SwiftTerm) means rewriting only that type.
@MainActor
public protocol TerminalRenderer: AnyObject {
    /// Live output from the block, in stream order.
    func feed(_ bytes: [UInt8])
    /// Replaces the whole screen: a full reset (RIS, `ESC c`) followed by `seed` (the block's
    /// screen as `terminal.format` VT), applied as one write so no blank frame is drawn between.
    func replaceScreen(with seed: [UInt8])
    /// The block's default colors, from a Rex `theme` message.
    func applyTheme(_ theme: RexTheme)
    /// Bytes the terminal writes back: the user's keys, paste, mouse and focus events, plus any
    /// answers to queries the renderer could not suppress. One stream for the renderer's lifetime.
    var input: AsyncStream<[UInt8]> { get }
    /// The grid size, each time it changes (keyboard, rotation, pinch zoom), starting with the
    /// first layout. One stream for the renderer's lifetime.
    var sizes: AsyncStream<GridSize> { get }
}

/// A terminal grid size. Cell sizes are in pixels, 0 when unknown.
public struct GridSize: Sendable, Hashable, CustomStringConvertible {
    public var columns: Int
    public var rows: Int
    public var cellWidthPx: Int
    public var cellHeightPx: Int

    public init(columns: Int, rows: Int, cellWidthPx: Int = 0, cellHeightPx: Int = 0) {
        self.columns = columns
        self.rows = rows
        self.cellWidthPx = cellWidthPx
        self.cellHeightPx = cellHeightPx
    }

    /// From a `com.superlogical.terminal.size` result; nil if it has no columns or rows.
    public init?(sizeResult: JSONValue) {
        guard let columns = sizeResult["columns"]?.intValue, let rows = sizeResult["rows"]?.intValue,
            columns > 0, rows > 0
        else { return nil }
        self.init(
            columns: columns, rows: rows, cellWidthPx: sizeResult["cell_width_px"]?.intValue ?? 0,
            cellHeightPx: sizeResult["cell_height_px"]?.intValue ?? 0)
    }

    /// Arguments for `com.superlogical.terminal.resize`; the cell size only when both are known.
    public var resizeArgs: JSONValue {
        var args: [String: JSONValue] = ["columns": .int(columns), "rows": .int(rows)]
        if cellWidthPx > 0 && cellHeightPx > 0 {
            args["cell_width_px"] = .int(cellWidthPx)
            args["cell_height_px"] = .int(cellHeightPx)
        }
        return .object(args)
    }

    public var description: String { "\(columns)x\(rows) (cell \(cellWidthPx)x\(cellHeightPx) px)" }
}

/// A Rex `theme` message: the block's default colors. Colors are normalized to `#rrggbb`; a color
/// that is missing or malformed is nil (the built-in one). `RexTheme()` is Rex's default colors.
public struct RexTheme: Sendable, Equatable, Codable {
    public var foreground: String?
    public var background: String?
    public var cursor: String?
    /// Changes to the 256-color palette, by index.
    public var palette: [Int: String]
    /// "light" or "dark"; nil when the terminal decides from `background`.
    public var scheme: String?

    public init(
        foreground: String? = nil, background: String? = nil, cursor: String? = nil, palette: [Int: String] = [:],
        scheme: String? = nil
    ) {
        self.foreground = foreground
        self.background = background
        self.cursor = cursor
        self.palette = palette
        self.scheme = scheme
    }

    public init(message: JSONValue) {
        var palette: [Int: String] = [:]
        for entry in message["palette"]?.arrayValue ?? [] {
            guard let text = entry.stringValue else { continue }
            let parts = text.split(separator: "=", maxSplits: 1)
            guard parts.count == 2, let index = Int(parts[0]), (0...255).contains(index),
                let color = Self.normalize(String(parts[1]))
            else { continue }
            palette[index] = color
        }
        self.init(
            foreground: Self.normalize(message["foreground"]?.stringValue),
            background: Self.normalize(message["background"]?.stringValue),
            cursor: Self.normalize(message["cursor"]?.stringValue), palette: palette,
            scheme: message["scheme"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 })
    }

    /// Arguments for `com.superlogical.terminal.set_theme`, the same fields as the `theme` message:
    /// the palette as `"index=#rrggbb"` by index; nil fields (and an empty palette) are left out.
    public var setThemeArgs: JSONValue {
        var args: [String: JSONValue] = [:]
        if let foreground { args["foreground"] = .string(foreground) }
        if let background { args["background"] = .string(background) }
        if let cursor { args["cursor"] = .string(cursor) }
        if !palette.isEmpty {
            args["palette"] = .array(palette.sorted { $0.key < $1.key }.map { .string("\($0.key)=\($0.value)") })
        }
        if let scheme { args["scheme"] = .string(scheme) }
        return .object(args)
    }

    /// `RRGGBB` or `#RRGGBB` → `#rrggbb`; anything else → nil.
    public static func normalize(_ value: String?) -> String? {
        guard var hex = value else { return nil }
        if hex.hasPrefix("#") { hex.removeFirst() }
        guard hex.count == 6, hex.allSatisfy(\.isHexDigit) else { return nil }
        return "#" + hex.lowercased()
    }
}
