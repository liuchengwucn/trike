import SwiftUI
import TrikeSession

/// The pane switcher: a floating capsule of chips, one per pane (its program tile and
/// name), in layout order with the floating panes last. The shown pane's chip sits on `keyOn` in
/// `accent`. Tap shows a pane; double-tap zooms it locally (or restores the layout). "+" at the end
/// splits the shown pane (a new shell on its right).
struct PaneBar: View {
    struct Chip: Identifiable, Hashable {
        let id: String
        let program: ProgramIdentity?
        let status: BlockStatus?
    }

    let chips: [Chip]
    /// The pane that has the page's focus.
    let shown: String?
    /// The pane zoomed locally, if any.
    let zoomed: String?
    let select: (String) -> Void
    let toggleZoom: (String) -> Void
    /// "+": split the shown pane; nil hides it.
    let split: (() -> Void)?
    /// False while a split is being made.
    let canSplit: Bool
    /// VoiceOver's Panes rotor jumps between the chips.
    @Namespace private var rotor

    var body: some View {
        FloatingCapsule(label: "Panes") {
            ViewThatFits(in: .horizontal) {
                row
                ScrollView(.horizontal, showsIndicators: false) { row }
            }
            if let split {
                CapsuleButton(systemImage: "plus", label: "Split Right", action: split)
                    .disabled(!canSplit)
            }
        }
        .accessibilityRotor(Text("Panes")) {
            ForEach(chips) { chip in
                AccessibilityRotorEntry(Text(PaneChip.name(of: chip)), id: chip.id, in: rotor)
            }
        }
    }

    private var row: some View {
        HStack(spacing: Tokens.Space.xs) {
            ForEach(chips) { chip in
                PaneChip(chip: chip, selected: chip.id == shown, zoomed: chip.id == zoomed)
                    .gesture(
                        TapGesture(count: 2).onEnded { toggleZoom(chip.id) }
                            .exclusively(before: TapGesture().onEnded { select(chip.id) }))
                    .accessibilityAction { select(chip.id) }
                    .accessibilityAction(named: Text(chip.id == zoomed ? "Restore Layout" : "Zoom Pane")) {
                        toggleZoom(chip.id)
                    }
                    .accessibilityRotorEntry(id: chip.id, in: rotor)
            }
        }
    }
}

private struct PaneChip: View {
    let chip: PaneBar.Chip
    let selected: Bool
    let zoomed: Bool

    var body: some View {
        HStack(spacing: Tokens.Space.s) {
            ProgramTile(
                kind: chip.program?.kind ?? .shell, name: chip.program?.name ?? "", status: chip.status,
                size: Tokens.Size.smallTile, ring: selected ? Tokens.Palette.keyOn : Tokens.Palette.raised,
                speaksStatus: true)
            Text(Self.name(of: chip))
                .font(Tokens.Font.group)
                .foregroundStyle(selected ? Tokens.Palette.accent : Tokens.Palette.ink)
                .lineLimit(1)
            if zoomed {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(Tokens.Font.detail.weight(.semibold))
                    .foregroundStyle(Tokens.Palette.accent)
                    .accessibilityHidden(true)
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)  // fits the capsule's fixed height
        .padding(.horizontal, Tokens.Space.m)
        .frame(minWidth: Tokens.Size.touch, minHeight: Tokens.Size.touch)
        .background {
            if selected { Capsule().fill(Tokens.Palette.keyOn) }
        }
        .contentShape(Capsule())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    /// The program's name ("claude", "zsh"), else "Shell".
    static func name(of chip: PaneBar.Chip) -> String {
        chip.program?.name.isEmpty == false ? chip.program!.name : String(localized: "Shell")
    }
}
