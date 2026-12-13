import SwiftUI
import TrikeSession

/// A program's state as a mark (docs/design.md, "Status marks"): a hollow `accent` ring while it
/// works, a solid `amber` dot while it waits for the user, a solid `danger` dot after an error. A
/// solid `accent` dot means unread, never working. Static: no animation, so it stays calm and cheap
/// in long lists. Decorative: the view that shows it speaks the state.
struct StatusMark: View {
    enum Style: Hashable { case working, waiting, error }
    let style: Style

    init(style: Style) { self.style = style }

    /// Nil for done, idle and no status.
    init?(_ status: BlockStatus?) {
        switch status?.state {
        case .working?: style = .working
        case .blocked?: style = .waiting
        case .error?: style = .error
        default: return nil
        }
    }

    /// The most urgent state among a session's panes: waiting, failed, working; nil when idle.
    init?(_ counts: StatusCounts) {
        if counts.blocked > 0 {
            style = .waiting
        } else if counts.error > 0 {
            style = .error
        } else if counts.working > 0 {
            style = .working
        } else {
            return nil
        }
    }

    var body: some View {
        Group {
            switch style {
            case .working: Circle().strokeBorder(Tokens.Palette.accent, lineWidth: Tokens.Size.workingRing)
            case .waiting: Circle().fill(Tokens.Palette.amber)
            case .error: Circle().fill(Tokens.Palette.danger)
            }
        }
        .frame(width: Tokens.Size.dot, height: Tokens.Size.dot)
        .accessibilityHidden(true)
    }
}

/// Three `accent` dots lit one after another, for a working row with room to spare (the activity
/// view's Working group). Still, all lit, under Reduce Motion. Decorative: the row speaks the state.
struct WorkingDots: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The opacity of a dot that is not lit.
    private static let dim = 0.3

    var body: some View {
        Group {
            if reduceMotion {
                dots(lit: nil)
            } else {
                PhaseAnimator([0, 1, 2]) { phase in
                    dots(lit: phase)
                } animation: { _ in
                    .easeInOut(duration: 0.45)
                }
            }
        }
        .accessibilityHidden(true)
    }

    /// `lit`: the bright dot; nil lights all three.
    private func dots(lit: Int?) -> some View {
        HStack(spacing: Tokens.Size.workingDotGap) {
            ForEach(0..<3, id: \.self) { index in
                Circle()
                    .fill(Tokens.Palette.accent)
                    .opacity(lit == nil || lit == index ? 1 : Self.dim)
                    .frame(width: Tokens.Size.workingDot, height: Tokens.Size.workingDot)
            }
        }
    }
}

/// A program's tile: the app's own glyph for `kind` on the `tile` plate, with its
/// `StatusMark` at the top-right corner, cut out of what the tile sits on: a hollow `accent` ring
/// while a program works, a solid `amber` dot while it waits, a solid `danger` dot after an error.
/// Done and idle show no mark. VoiceOver reads the program's name and its status.
struct ProgramTile: View {
    let kind: ProgramKind
    /// What runs ("claude", "zsh"): spoken, and the letter of an `other` tile.
    let name: String
    let status: BlockStatus?
    /// The side of the plate (`Tokens.Size.tile` in rows, `smallTile` in pane chips).
    let size: CGFloat
    /// What the tile sits on: the ring around the status dot is cut out of it.
    var ring: Color = Tokens.Palette.surface
    /// VoiceOver reads the status with the name. Off where the status is read nearby anyway (a
    /// window row's second line).
    var speaksStatus = true

    var body: some View {
        RoundedRectangle(cornerRadius: Tokens.Radius.tile(size), style: .continuous)
            .fill(Tokens.Palette.tile)
            .frame(width: size, height: size)
            .overlay {
                ProgramGlyph(kind: kind, name: name, size: size * ProgramGlyph.share)
                    // The plate is light in both appearances: a glyph's accent takes its light value.
                    .environment(\.colorScheme, .light)
            }
            .overlay(alignment: .topTrailing) {
                if let mark = StatusMark(status) {
                    // The rim fills the ring's hole too: it reads on the plate, hollow.
                    mark
                        .padding(Tokens.Size.badgeRing)
                        .background(Circle().fill(ring))
                        .offset(x: Tokens.Size.dot / 2, y: -Tokens.Size.dot / 2)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(accessibilityText))
    }

    /// "claude, Waiting for permission"
    private var accessibilityText: String {
        let program = name.isEmpty ? String(localized: "Shell") : name
        guard speaksStatus, let state = status?.stateLabel, StatusMark(status) != nil else { return program }
        return "\(program), \(state)"
    }
}

/// A program's mark, drawn by the app: strokes on a 24-unit grid, one weight (1.75 units), round
/// caps and joins, in `tileInk`, with at most one accent (the shell's prompt in `ok`). No product
/// logos. `other` shows the first letter of the program's name.
struct ProgramGlyph: View {
    let kind: ProgramKind
    let name: String
    /// The side of the glyph's box (the 24-unit grid is scaled to it).
    let size: CGFloat

    /// The glyph box as a share of the plate.
    static let share: CGFloat = 0.78
    /// The grid and the stroke weight, in grid units.
    nonisolated static let grid: CGFloat = 24
    static let weight: CGFloat = 1.75

    var body: some View {
        if kind == .other {
            Text(verbatim: name.first.map { String($0).uppercased() } ?? "?")
                .font(Tokens.Font.tileLetter(size / Self.share))
                .foregroundStyle(Tokens.Palette.tileInk)
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .frame(width: size, height: size)
        } else {
            GlyphShape(kind: kind)
                .stroke(
                    kind == .shell ? Tokens.Palette.ok : Tokens.Palette.tileInk,
                    style: StrokeStyle(lineWidth: Self.weight * size / Self.grid, lineCap: .round, lineJoin: .round)
                )
                .frame(width: size, height: size)
        }
    }
}

/// The outline of a glyph, laid out on the 24-unit grid and scaled to the rect.
private struct GlyphShape: Shape {
    let kind: ProgramKind

    func path(in rect: CGRect) -> Path {
        let scale = min(rect.width, rect.height) / ProgramGlyph.grid
        let path = Self.path(kind)
        return path.applying(
            CGAffineTransform(translationX: rect.minX, y: rect.minY).scaledBy(x: scale, y: scale))
    }

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    private static func path(_ kind: ProgramKind) -> Path {
        var p = Path()
        switch kind {
        case .claude:
            // A six-ray asterisk.
            for degrees in [90.0, 30.0, 150.0] {
                let angle = degrees * .pi / 180
                let dx = 8.5 * cos(angle), dy = 8.5 * sin(angle)
                p.move(to: CGPoint(x: 12 - dx, y: 12 - dy))
                p.addLine(to: CGPoint(x: 12 + dx, y: 12 + dy))
            }
        case .codex:
            // A flat-topped hexagon with a text cursor.
            p.addPath(polygon(sides: 6, radius: 9, rotation: 0))
            p.move(to: CGPoint(x: 12, y: 8.5))
            p.addLine(to: CGPoint(x: 12, y: 15.5))
            p.move(to: CGPoint(x: 10.5, y: 8.5))
            p.addLine(to: CGPoint(x: 13.5, y: 8.5))
            p.move(to: CGPoint(x: 10.5, y: 15.5))
            p.addLine(to: CGPoint(x: 13.5, y: 15.5))
        case .gemini:
            // A four-point sparkle.
            let top = CGPoint(x: 12, y: 3), right = CGPoint(x: 21, y: 12)
            let bottom = CGPoint(x: 12, y: 21), left = CGPoint(x: 3, y: 12)
            p.move(to: top)
            p.addQuadCurve(to: right, control: CGPoint(x: 13, y: 11))
            p.addQuadCurve(to: bottom, control: CGPoint(x: 13, y: 13))
            p.addQuadCurve(to: left, control: CGPoint(x: 11, y: 13))
            p.addQuadCurve(to: top, control: CGPoint(x: 11, y: 11))
            p.closeSubpath()
        case .antigravity:
            // An upward chevron over a line.
            p.move(to: CGPoint(x: 4.5, y: 14.5))
            p.addLine(to: CGPoint(x: 12, y: 6.5))
            p.addLine(to: CGPoint(x: 19.5, y: 14.5))
            p.move(to: CGPoint(x: 4.5, y: 19))
            p.addLine(to: CGPoint(x: 19.5, y: 19))
        case .opencode:
            // { }
            p.addPath(brace())
            p.addPath(brace().applying(CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: 24, ty: 0)))
        case .cursor:
            // An arrow pointer.
            p.move(to: CGPoint(x: 7, y: 4))
            p.addLine(to: CGPoint(x: 7, y: 18.5))
            p.addLine(to: CGPoint(x: 10.75, y: 15))
            p.addLine(to: CGPoint(x: 13.25, y: 20.25))
            p.addLine(to: CGPoint(x: 15.5, y: 19.25))
            p.addLine(to: CGPoint(x: 13, y: 14))
            p.addLine(to: CGPoint(x: 18, y: 14))
            p.closeSubpath()
        case .copilot:
            // Goggles: two lenses and a bridge.
            p.addRoundedRect(
                in: CGRect(x: 2.5, y: 8, width: 8, height: 8), cornerSize: CGSize(width: 3, height: 3))
            p.addRoundedRect(
                in: CGRect(x: 13.5, y: 8, width: 8, height: 8), cornerSize: CGSize(width: 3, height: 3))
            p.move(to: CGPoint(x: 10.5, y: 11))
            p.addQuadCurve(to: CGPoint(x: 13.5, y: 11), control: CGPoint(x: 12, y: 9.5))
        case .vim:
            // A slab-serif "v".
            p.move(to: CGPoint(x: 6.5, y: 5.5))
            p.addLine(to: CGPoint(x: 12, y: 18.5))
            p.addLine(to: CGPoint(x: 17.5, y: 5.5))
            p.move(to: CGPoint(x: 4, y: 5.5))
            p.addLine(to: CGPoint(x: 9, y: 5.5))
            p.move(to: CGPoint(x: 15, y: 5.5))
            p.addLine(to: CGPoint(x: 20, y: 5.5))
        case .emacs:
            // A rounded "e".
            p.move(to: CGPoint(x: 6.5, y: 12))
            p.addLine(to: CGPoint(x: 17.5, y: 12))
            p.addCurve(to: CGPoint(x: 12, y: 6), control1: CGPoint(x: 17.5, y: 8.7), control2: CGPoint(x: 15.1, y: 6))
            p.addCurve(to: CGPoint(x: 6, y: 12), control1: CGPoint(x: 8.7, y: 6), control2: CGPoint(x: 6, y: 8.7))
            p.addCurve(to: CGPoint(x: 12, y: 18), control1: CGPoint(x: 6, y: 15.3), control2: CGPoint(x: 8.7, y: 18))
            p.addCurve(
                to: CGPoint(x: 17, y: 15.5), control1: CGPoint(x: 14.1, y: 18), control2: CGPoint(x: 15.9, y: 17))
        case .node:
            // A pointy-topped hexagon.
            p.addPath(polygon(sides: 6, radius: 9, rotation: -.pi / 2))
        case .python:
            // Two interlocked rounded squares.
            p.addRoundedRect(in: CGRect(x: 4, y: 4, width: 10, height: 10), cornerSize: CGSize(width: 3, height: 3))
            p.addRoundedRect(in: CGRect(x: 10, y: 10, width: 10, height: 10), cornerSize: CGSize(width: 3, height: 3))
        case .git:
            // A branch fork: a trunk, and a branch that leaves it.
            let r = 2.25
            p.addEllipse(in: CGRect(x: 7 - r, y: 5.5 - r, width: 2 * r, height: 2 * r))
            p.addEllipse(in: CGRect(x: 7 - r, y: 18.5 - r, width: 2 * r, height: 2 * r))
            p.addEllipse(in: CGRect(x: 17 - r, y: 7.5 - r, width: 2 * r, height: 2 * r))
            p.move(to: CGPoint(x: 7, y: 5.5 + r))
            p.addLine(to: CGPoint(x: 7, y: 18.5 - r))
            p.move(to: CGPoint(x: 17, y: 7.5 + r))
            p.addCurve(to: CGPoint(x: 7, y: 15), control1: CGPoint(x: 17, y: 13.5), control2: CGPoint(x: 9, y: 12))
        case .ssh:
            // A key: a round bow, a shaft and two teeth.
            p.addEllipse(in: CGRect(x: 3.5, y: 8, width: 8, height: 8))
            p.move(to: CGPoint(x: 11.5, y: 12))
            p.addLine(to: CGPoint(x: 20.5, y: 12))
            p.move(to: CGPoint(x: 17, y: 12))
            p.addLine(to: CGPoint(x: 17, y: 15))
            p.move(to: CGPoint(x: 20.5, y: 12))
            p.addLine(to: CGPoint(x: 20.5, y: 15.5))
        case .docker:
            // Stacked boxes, three, two and one.
            let side = 5.0
            for (x, y) in [(4.5, 14.5), (9.5, 14.5), (14.5, 14.5), (7, 9.5), (12, 9.5), (9.5, 4.5)] {
                p.addRect(CGRect(x: x, y: y, width: side, height: side))
            }
        case .top:
            // A bar chart.
            for (x, top) in [(5.5, 13.5), (10, 7), (14.5, 11), (19, 4.5)] {
                p.move(to: CGPoint(x: x, y: 19.5))
                p.addLine(to: CGPoint(x: x, y: top))
            }
        case .shell:
            // >_
            p.move(to: CGPoint(x: 5, y: 7.5))
            p.addLine(to: CGPoint(x: 10, y: 12))
            p.addLine(to: CGPoint(x: 5, y: 16.5))
            p.move(to: CGPoint(x: 12.5, y: 17))
            p.addLine(to: CGPoint(x: 19, y: 17))
        case .other:
            break  // a letter, not a shape (`ProgramGlyph`)
        }
        return p
    }

    /// A regular polygon around the grid's centre.
    private static func polygon(sides: Int, radius: CGFloat, rotation: CGFloat) -> Path {
        var p = Path()
        for index in 0..<sides {
            let angle = rotation + CGFloat(index) * 2 * .pi / CGFloat(sides)
            let point = CGPoint(x: 12 + radius * cos(angle), y: 12 + radius * sin(angle))
            if index == 0 { p.move(to: point) } else { p.addLine(to: point) }
        }
        p.closeSubpath()
        return p
    }

    /// The left brace, "{", on the left half of the grid.
    private static func brace() -> Path {
        var p = Path()
        p.move(to: CGPoint(x: 9.5, y: 4.5))
        p.addCurve(to: CGPoint(x: 7.25, y: 7), control1: CGPoint(x: 7.75, y: 4.5), control2: CGPoint(x: 7.25, y: 5.25))
        p.addLine(to: CGPoint(x: 7.25, y: 10))
        p.addCurve(to: CGPoint(x: 4.75, y: 12), control1: CGPoint(x: 7.25, y: 11.25), control2: CGPoint(x: 6.25, y: 12))
        p.addCurve(to: CGPoint(x: 7.25, y: 14), control1: CGPoint(x: 6.25, y: 12), control2: CGPoint(x: 7.25, y: 12.75))
        p.addLine(to: CGPoint(x: 7.25, y: 17))
        p.addCurve(
            to: CGPoint(x: 9.5, y: 19.5), control1: CGPoint(x: 7.25, y: 18.75), control2: CGPoint(x: 7.75, y: 19.5))
        return p
    }
}

#if DEBUG
    /// Every glyph at both tile sizes, and the status badges (`TRIKE_DEBUG_SCREEN=icons`).
    struct ProgramTileGallery: View {
        private static let statuses: [BlockStatus?] = [
            nil, BlockStatus(state: .working), BlockStatus(state: .blocked, kind: .permission),
            BlockStatus(state: .error), BlockStatus(state: .done),
        ]

        var body: some View {
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: Tokens.Space.xl) {
                        HStack(spacing: Tokens.Space.l) {
                            ForEach(Self.statuses.indices, id: \.self) { index in
                                ProgramTile(
                                    kind: .claude, name: "claude", status: Self.statuses[index], size: Tokens.Size.tile,
                                    ring: Tokens.Palette.page)
                            }
                        }
                        HStack(spacing: Tokens.Space.l) {
                            ForEach(Self.statuses.indices, id: \.self) { index in
                                ProgramTile(
                                    kind: .codex, name: "codex", status: Self.statuses[index],
                                    size: Tokens.Size.smallTile, ring: Tokens.Palette.page)
                            }
                        }
                        // The session header's marks: working, waiting, error; then unread and the
                        // activity view's working dots.
                        HStack(spacing: Tokens.Space.l) {
                            ForEach([StatusMark.Style.working, .waiting, .error], id: \.self) { style in
                                StatusMark(style: style)
                            }
                            Circle()
                                .fill(Tokens.Palette.accent)
                                .frame(width: Tokens.Size.dot, height: Tokens.Size.dot)
                            WorkingDots()
                        }
                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 2 * Tokens.Size.tile + Tokens.Space.xl))],
                            alignment: .leading, spacing: Tokens.Space.l
                        ) {
                            ForEach(ProgramKind.allCases, id: \.self) { kind in
                                VStack(spacing: Tokens.Space.xs) {
                                    HStack(alignment: .bottom, spacing: Tokens.Space.s) {
                                        ProgramTile(kind: kind, name: kind.rawValue, status: nil, size: Tokens.Size.tile)
                                        ProgramTile(
                                            kind: kind, name: kind.rawValue, status: nil, size: Tokens.Size.smallTile)
                                    }
                                    Text(verbatim: kind.rawValue)
                                        .font(Tokens.Font.detail)
                                        .foregroundStyle(Tokens.Palette.muted)
                                }
                            }
                        }
                    }
                    .padding(Tokens.Space.l)
                }
                .background(Tokens.Palette.page)
                .navigationTitle(Text(verbatim: "Program tiles"))
                .navigationBarTitleDisplayMode(.inline)
            }
        }
    }
#endif
