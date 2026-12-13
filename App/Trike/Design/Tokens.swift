import SwiftUI
import UIKit

/// Every color, font size, spacing, radius and control size in the app (docs/design.md). A view
/// that needs a value this has not got is a broken view, not a special case.
enum Tokens {
    enum Palette {
        static let page = Color(uiColor: UIPalette.page)  // grouped background
        static let surface = Color(uiColor: UIPalette.surface)  // cards, sheets
        static let raised = Color(uiColor: UIPalette.raised)  // floating pills/circles
        static let key = Color(uiColor: UIPalette.key)  // key plates
        static let keyOn = Color(uiColor: UIPalette.keyOn)  // armed key
        static let keyDown = Color(uiColor: UIPalette.keyDown)  // a key plate under the finger
        static let line = Color(uiColor: UIPalette.line)
        static let ink = Color(uiColor: UIPalette.ink)
        static let muted = Color(uiColor: UIPalette.muted)
        static let accent = Color(uiColor: UIPalette.accent)
        static let onAccent = Color(uiColor: UIPalette.onAccent)  // text on an accent plate
        static let ok = Color(uiColor: UIPalette.ok)  // online, running, direct
        static let amber = Color(uiColor: UIPalette.amber)  // waiting, relay, warning
        static let danger = Color(uiColor: UIPalette.danger)  // failure, removal
        static let tile = Color(uiColor: UIPalette.tile)  // plate behind a program glyph
        static let tileInk = Color(hex: 0x1C1C1E)
        /// The terminal page's paper before any terminal has drawn (Ghostty's colors are dark).
        static let terminalFallback = Color(hex: 0x000000)
        /// Text on `terminalFallback` (the appearance preview before the Mac's colors are known).
        static let terminalFallbackInk = Color(hex: 0xFFFFFF)
        /// The 1 pt line between two panes of a split window: drawn on the terminal's paper, whose
        /// grey `line` can match (Ghostty's default background is close to the dark `line`).
        static let paneDivider = muted.opacity(0.5)
        /// Dims a frozen terminal screen while it reloads.
        static let scrim = Color(hex: 0x000000).opacity(0.35)
        /// A floating control's fill: `raised`, letting a little of the material under it through.
        static let floating = raised.opacity(0.86)
        /// The soft shadow under a floating control, light mode only (at night `raised` and
        /// `line` do its job).
        static let shadow = Color(uiColor: UIPalette.shadow)
        /// The changes view's diff: an added or removed line's background, and the darker
        /// background of the words that changed within it (intraline).
        static let diffAdded = Color(uiColor: UIPalette.diffAdded)
        static let diffRemoved = Color(uiColor: UIPalette.diffRemoved)
        static let diffAddedStrong = Color(uiColor: UIPalette.diffAddedStrong)
        static let diffRemovedStrong = Color(uiColor: UIPalette.diffRemovedStrong)
        /// The band behind a diff's hunk header ("@@ -1,5 +1,6 @@").
        static let diffHunk = Color(uiColor: UIPalette.diffHunk)
    }

    /// The palette's adaptive colors as UIKit has them (the key bar is a UIKit view); `Palette`
    /// is made from these, so each value is written once.
    enum UIPalette {
        static let page = adaptive(light: 0xF2F2F7, dark: 0x0A0A0B)
        static let surface = adaptive(light: 0xFFFFFF, dark: 0x161618)
        static let raised = adaptive(light: 0xFFFFFF, dark: 0x242427)
        static let key = adaptive(light: 0xE9E9EF, dark: 0x232326)
        static let keyOn = adaptive(light: 0xDCE7FB, dark: 0x12345C)
        static let keyDown = adaptive(light: 0xD1D1D8, dark: 0x3A3A3E)
        static let line = adaptive(light: 0xD9D9DE, dark: 0x2C2C2E)
        static let ink = adaptive(light: 0x1C1C1E, dark: 0xF2F2F7)
        static let muted = adaptive(light: 0x63636A, dark: 0x98989F)
        static let accent = adaptive(light: 0x0A62E8, dark: 0x0A84FF)
        static let onAccent = adaptive(light: 0xFFFFFF, dark: 0xFFFFFF)
        static let ok = adaptive(light: 0x137A3D, dark: 0x30D158)
        static let amber = adaptive(light: 0x9A6300, dark: 0xFFD60A)
        static let danger = adaptive(light: 0xC7162B, dark: 0xFF453A)
        static let tile = adaptive(light: 0xF2F0EB, dark: 0xE9E7E2)
        static let shadow = UIColor { $0.userInterfaceStyle == .dark ? .clear : UIColor(white: 0, alpha: 0.18) }
        /// Diff colors, drawn on `surface` with `ink` text: tints of `ok` and `danger`.
        static let diffAdded = adaptive(light: 0xE6F6EA, dark: 0x1A2D20)
        static let diffRemoved = adaptive(light: 0xFCEBEC, dark: 0x331E1F)
        static let diffAddedStrong = adaptive(light: 0xAEE9BC, dark: 0x22603A)
        static let diffRemovedStrong = adaptive(light: 0xF6C2C4, dark: 0x7A3133)
        static let diffHunk = adaptive(light: 0xEBF2FC, dark: 0x17212F)
        /// A page dot that is not the current one (the current one is `ink`).
        static let dotOff = muted.withAlphaComponent(0.4)
        /// `Palette.floating`: a floating control's fill over its material.
        static let floating = raised.withAlphaComponent(0.86)

        /// A color that follows the light/dark appearance.
        static func adaptive(light: UInt32, dark: UInt32) -> UIColor {
            let light = UIColor(hex: light)
            let dark = UIColor(hex: dark)
            return UIColor { $0.userInterfaceStyle == .dark ? dark : light }
        }
    }

    /// Five sizes, five jobs (28, 20, 17, 15, 13 pt at the default text size), plus monospace for
    /// paths, chords and figures. Built on text styles whose default sizes are those, so they all
    /// scale with Dynamic Type.
    enum Font {
        static let display = SwiftUI.Font.title.bold()  // 28: empty screens
        static let title = SwiftUI.Font.title3.weight(.semibold)  // 20: a host, a sheet title
        static let body = SwiftUI.Font.body  // 17: a row's title
        static let group = SwiftUI.Font.subheadline.weight(.medium)  // 15: a session's label, a key, a chip
        static let detail = SwiftUI.Font.footnote  // 13: details
        static let mono = SwiftUI.Font.system(.footnote, design: .monospaced)  // 13: paths, chords, figures
        /// The letter on a program tile without a glyph: half the plate, fixed (the plate does not
        /// follow Dynamic Type either).
        static func tileLetter(_ plate: CGFloat) -> SwiftUI.Font {
            .system(size: plate / 2, weight: .semibold, design: .rounded)
        }
    }

    /// The type of the key bar (UIKit): `group` (15, medium) on a key, `body` (17) for a key of one
    /// character (a lone `~` or `` ` `` at 15 is a speck), `mono` for a chord. Fixed, like the keys,
    /// which do not follow Dynamic Type either. Also `body` for the compose box's text, which does.
    enum UIFonts {
        static let key = UIFont.systemFont(ofSize: 15, weight: .medium)
        static let character = UIFont.systemFont(ofSize: 17, weight: .medium)
        static let chord = UIFont.monospacedSystemFont(ofSize: 13, weight: .medium)
        /// `Font.body` (17) for UIKit text that follows Dynamic Type (the compose box): read at
        /// the current size; the view keeps it current with `adjustsFontForContentSizeCategory`.
        static var body: UIFont { .preferredFont(forTextStyle: .body) }
        /// The SF Symbols on keys, matched to `key`.
        static let symbol = UIImage.SymbolConfiguration(font: key)
    }

    enum Space {
        static let xs: CGFloat = 4, s: CGFloat = 8, m: CGFloat = 12, l: CGFloat = 16, xl: CGFloat = 24
        /// Between the two lines of a row's text (a file name and its folder).
        static let xxs: CGFloat = 2
    }

    enum Radius {
        static let card: CGFloat = 12, sheet: CGFloat = 20, key: CGFloat = 8
        /// A pane in the layout hint's drawing.
        static let hintPane: CGFloat = 2
        /// A program tile's corner: a quarter of its side (8 at `Size.tile`).
        static func tile(_ side: CGFloat) -> CGFloat { side / 4 }
    }

    /// The shadow under a floating control (its color is `Palette.shadow`).
    enum Elevation {
        static let radius: CGFloat = 8, y: CGFloat = 2
    }

    enum Size {
        static let touch: CGFloat = 44  // minimum hit target
        static let circle: CGFloat = 44  // floating round button
        static let capsule: CGFloat = 52  // dock / pill height
        static let tile: CGFloat = 32  // program tile in rows
        static let smallTile: CGFloat = 22  // program tile in pane chips
        static let key: CGFloat = 40  // key bar key height
        static let hairline: CGFloat = 0.5  // the rim of a floating control
        static let capsuleInset: CGFloat = 6  // a capsule's horizontal padding
        static let dot: CGFloat = 8  // a status mark (a host's connection, a tile's badge, unread)
        static let smallDot: CGFloat = 6  // the unread dot after a session's tab count
        static let badgeRing: CGFloat = 2  // the ring cut around a tile's status dot
        static let workingRing: CGFloat = 1.5  // the stroke of the hollow "working" mark (a `dot` across)
        static let workingDot: CGFloat = 4  // one of the three "working" dots in an activity row
        static let workingDotGap: CGFloat = 3  // between two "working" dots
        static let row: CGFloat = 56  // a home row (a window) at the default text size
        static let topBar: CGFloat = 56  // the terminal page's floating top bar
        static let paneOutline: CGFloat = 1.5  // the outline of the focused pane in a split window
        static let layoutHint: CGFloat = 56  // the width of the layout hint's drawing
        static let layoutHintAspect: CGFloat = 10.0 / 16.0  // its height over width: a 16:10 Mac window
        static let hintGap: CGFloat = 2  // between two panes in the layout hint
        static let hintStroke: CGFloat = 1  // the outline of an unshown pane in the layout hint
        static let paneTile: CGFloat = 16  // the program tile of a pane's line in a tab card
        static let tabCard: CGFloat = 150  // a tab card's minimum width (the grid's adaptive column)
        static let tabCardHeight: CGFloat = 128  // a tab card's minimum height
        static let currentOutline: CGFloat = 2  // the outline of the current tab's card
        static let popoverWidth: CGFloat = 540  // a popover on iPad (the tab grid)
        static let popoverHeight: CGFloat = 620
        static let keyGap: CGFloat = 6  // between two key plates on the key bar
        static let pageDot: CGFloat = 5  // a key bar page dot
        static let joystick: CGFloat = 64  // the joystick's pad while it is held
        static let joystickKnob: CGFloat = 24  // the knob that follows the finger on the pad
        static let themeCard: CGFloat = 150  // a theme card's minimum width (the gallery's adaptive column)
        static let themeChip: CGFloat = 28  // the theme sample on a settings row
        static let themeCursorWidth: CGFloat = 10  // the cursor drawn on a theme card
        static let themeCursorHeight: CGFloat = 22
        static let swatch: CGFloat = 16  // one color dot of a theme card's swatch row
        static let swatchOverlap: CGFloat = 4  // how far two swatch dots overlap
        static let readableWidth: CGFloat = 540  // the onboarding's column on a wide screen
        static let hero: CGFloat = 64  // the symbol plate atop an onboarding step
        static let stepNumber: CGFloat = 28  // the numbered circle of a setup step
        static let tabStop = 4  // the columns a tab takes in a diff line
    }
}

extension Color {
    /// An opaque sRGB color from `0xRRGGBB`.
    init(hex: UInt32) {
        self.init(uiColor: UIColor(hex: hex))
    }
}

extension UIColor {
    /// An opaque sRGB color from `0xRRGGBB`.
    convenience init(hex: UInt32) {
        self.init(
            red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}
