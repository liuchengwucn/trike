import SwiftUI

// The controls that float over the list and the terminal (docs/design.md): one material, one rim,
// one shadow (light mode only), and a hit target of at least `Tokens.Size.touch` everywhere.
// iOS 18: `Material` stands in for glass; no Liquid Glass APIs.

/// A round floating button with an SF Symbol, `Tokens.Size.circle` across. `label` is what
/// VoiceOver speaks (the action, e.g. "Search"). Disabled, the symbol is `muted`.
struct FloatingCircleButton: View {
    let systemImage: String
    let label: LocalizedStringKey
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            FloatingCircleLabel(systemImage: systemImage, enabled: isEnabled)
        }
        .buttonStyle(.plain)
        .frame(minWidth: Tokens.Size.touch, minHeight: Tokens.Size.touch)
        .accessibilityLabel(Text(label))
    }
}

/// The look of a `FloatingCircleButton`, for a control that is not a button (a `Menu`'s label).
struct FloatingCircleLabel: View {
    let systemImage: String
    var enabled = true

    var body: some View {
        Image(systemName: systemImage)
            .font(Tokens.Font.body.weight(.semibold))
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)  // fits the fixed plate
            .foregroundStyle(enabled ? Tokens.Palette.ink : Tokens.Palette.muted)
            .frame(width: Tokens.Size.circle, height: Tokens.Size.circle)
            .floatingSurface(Circle())
            .contentShape(Circle())
    }
}

/// A floating pill, `Tokens.Size.capsule` high, holding a row of controls (`CapsuleButton`s).
/// With a `label`, VoiceOver announces the group by it.
struct FloatingCapsule<Content: View>: View {
    let label: LocalizedStringKey?
    let content: Content

    init(label: LocalizedStringKey? = nil, @ViewBuilder content: () -> Content) {
        self.label = label
        self.content = content()
    }

    var body: some View {
        HStack(spacing: 0) {
            content
        }
        .padding(.horizontal, Tokens.Size.capsuleInset)
        .frame(height: Tokens.Size.capsule)
        .floatingSurface(Capsule())
        .accessibilityElement(children: .contain)
        .modifier(OptionalAccessibilityLabel(label: label))
    }
}

/// One control inside a `FloatingCapsule`: an SF Symbol on a `Tokens.Size.touch` square target.
/// `selected` puts it on the armed-key plate (and tells VoiceOver). Disabled, the symbol is `muted`.
struct CapsuleButton: View {
    let systemImage: String
    let label: LocalizedStringKey
    var selected = false
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(Tokens.Font.body.weight(.semibold))
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)  // fits the fixed plate
                .foregroundStyle(
                    !isEnabled ? Tokens.Palette.muted : selected ? Tokens.Palette.accent : Tokens.Palette.ink)
                .frame(width: Tokens.Size.touch, height: Tokens.Size.touch)
                .background {
                    if selected { Circle().fill(Tokens.Palette.keyOn) }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(label))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// A floating banner ("Disconnected, reconnecting…"): an icon in `tint`, the text, an optional
/// action button ("Retry"), and an optional close (×) button. The text and the action's title are
/// shown as given (callers localize both with `String(localized:)`, so they always agree).
struct BannerCapsule: View {
    let text: String
    let systemImage: String
    let tint: Color
    var action: (title: String, handler: () -> Void)? = nil
    var close: (() -> Void)? = nil

    var body: some View {
        MessageCapsule(text: text, action: action, close: close) {
            Image(systemName: systemImage)
                .font(Tokens.Font.detail.weight(.semibold))
                .foregroundStyle(tint)
                .accessibilityHidden(true)
        }
    }
}

/// A short floating message at the bottom ("Closed · Undo", an error), with an optional action.
/// The text and the action's title are shown as given (callers localize them).
struct ToastCapsule: View {
    let text: String
    var action: (title: String, handler: () -> Void)? = nil

    var body: some View {
        MessageCapsule(text: text, action: action, close: nil) { EmptyView() }
    }
}

/// The layout `BannerCapsule` and `ToastCapsule` share: leading mark, text, action, close. The
/// text is one VoiceOver element; the action and the close stay separate buttons.
private struct MessageCapsule<Leading: View>: View {
    let text: String
    let action: (title: String, handler: () -> Void)?
    let close: (() -> Void)?
    @ViewBuilder let leading: Leading

    var body: some View {
        HStack(spacing: Tokens.Space.m) {
            HStack(spacing: Tokens.Space.s) {
                leading
                Text(text)
                    .font(Tokens.Font.detail)
                    .foregroundStyle(Tokens.Palette.ink)
                    .lineLimit(2)
            }
            .accessibilityElement(children: .combine)
            if let action {
                Button(action: action.handler) {
                    Text(verbatim: action.title)
                        .font(Tokens.Font.detail.weight(.semibold))
                        .foregroundStyle(Tokens.Palette.accent)
                        .frame(minWidth: Tokens.Size.touch, minHeight: Tokens.Size.touch)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            if let close {
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(Tokens.Font.detail.weight(.semibold))
                        .foregroundStyle(Tokens.Palette.muted)
                        .frame(minWidth: Tokens.Size.touch, minHeight: Tokens.Size.touch)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Dismiss"))
            }
        }
        .padding(.horizontal, Tokens.Space.l)
        .frame(minHeight: Tokens.Size.touch)
        .floatingSurface(Capsule())
    }
}

/// `accessibilityLabel` only when there is one (a container without a label keeps its children's).
private struct OptionalAccessibilityLabel: ViewModifier {
    let label: LocalizedStringKey?

    func body(content: Content) -> some View {
        if let label {
            content.accessibilityLabel(Text(label))
        } else {
            content
        }
    }
}

extension View {
    /// The floating look in `shape`: `Tokens.Palette.raised` over `.regularMaterial`, a hairline
    /// rim in `Tokens.Palette.line`, and a soft shadow in light mode only.
    func floatingSurface<S: InsettableShape>(_ shape: S) -> some View {
        background {
            ZStack {
                shape.fill(.regularMaterial)
                shape.fill(Tokens.Palette.floating)
            }
            .compositingGroup()
            .shadow(color: Tokens.Palette.shadow, radius: Tokens.Elevation.radius, y: Tokens.Elevation.y)
        }
        .overlay {
            shape.strokeBorder(Tokens.Palette.line, lineWidth: Tokens.Size.hairline)
        }
    }
}
