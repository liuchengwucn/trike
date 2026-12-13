import SwiftUI
import TrikeSession

/// Where the shown pane sits in the window: the tiled layout drawn small, with the shown
/// pane filled in `accent` and the others outlined in `muted`. Always in the same landscape 16:10
/// box (the Mac window the layout comes from), whatever the phone's pane area or orientation is, so
/// the drawing keeps its shape from one switch to the next. The page shows it briefly after a
/// switch in single-pane mode.
struct LayoutHint: View {
    let layout: WindowLayout
    let shown: String?

    var body: some View {
        let width = Tokens.Size.layoutHint
        let height = (width * Tokens.Size.layoutHintAspect).rounded()
        let frames = layout.frames(in: CGSize(width: width, height: height), divider: Tokens.Size.hintGap)
        ZStack(alignment: .topLeading) {
            ForEach(layout.tiledBlockIDs, id: \.self) { id in
                if let frame = frames[id] {
                    pane(id == shown)
                        .frame(width: frame.width, height: frame.height)
                        .offset(x: frame.minX, y: frame.minY)
                }
            }
        }
        .frame(width: width, height: height, alignment: .topLeading)
        .padding(Tokens.Space.s)
        .floatingSurface(RoundedRectangle(cornerRadius: Tokens.Radius.key, style: .continuous))
        .accessibilityHidden(true)
    }

    @ViewBuilder private func pane(_ shown: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: Tokens.Radius.hintPane, style: .continuous)
        if shown {
            shape.fill(Tokens.Palette.accent)
        } else {
            shape.strokeBorder(Tokens.Palette.muted, lineWidth: Tokens.Size.hintStroke)
        }
    }
}
