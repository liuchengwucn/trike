import SwiftUI

// The building blocks of the onboarding's pages (`OnboardingView`).

/// One step's page: the step dots, a symbol plate, the title and a line under it (centered), then
/// the step's content, centered vertically while it fits. On a phone the actions stay at the
/// bottom; on a wide screen (one readable column), in landscape on a phone, or at the accessibility
/// text sizes (where they would cover the content) they follow the content.
struct OnboardingPage<Content: View, Actions: View>: View {
    let step: OnboardingView.Step
    let systemImage: String
    var tint = Tokens.Palette.accent
    let title: Text
    let message: Text
    @ViewBuilder let content: Content
    @ViewBuilder let actions: Actions
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var typeSize

    /// The actions follow the content instead of staying at the bottom.
    private var inline: Bool {
        sizeClass == .regular || verticalSizeClass == .compact || typeSize.isAccessibilitySize
    }

    var body: some View {
        ScrollView {
            VStack(spacing: Tokens.Space.xl) {
                VStack(spacing: Tokens.Space.l) {
                    OnboardingStepDots(current: step)
                    Image(systemName: systemImage)
                        .font(Tokens.Font.display)
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)  // fits the fixed plate
                        .foregroundStyle(Tokens.Palette.onAccent)
                        .frame(width: Tokens.Size.hero, height: Tokens.Size.hero)
                        .background(RoundedRectangle(cornerRadius: Tokens.Radius.sheet).fill(tint))
                        .accessibilityHidden(true)
                    VStack(spacing: Tokens.Space.s) {
                        title
                            .font(Tokens.Font.display)
                            .foregroundStyle(Tokens.Palette.ink)
                            .accessibilityAddTraits(.isHeader)
                        message
                            .font(Tokens.Font.body)
                            .foregroundStyle(Tokens.Palette.muted)
                    }
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                }
                content
                if inline { actionStack }
            }
            .frame(maxWidth: Tokens.Size.readableWidth)
            .padding(.horizontal, Tokens.Space.xl)
            .padding(.vertical, Tokens.Space.xl)
            .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.center, for: .alignment)
        .scrollBounceBehavior(.basedOnSize)
        .background(Tokens.Palette.page.ignoresSafeArea())
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !inline {
                actionStack
                    .padding(.horizontal, Tokens.Space.xl)
                    .padding(.top, Tokens.Space.m)
                    .padding(.bottom, Tokens.Space.s)
                    .frame(maxWidth: .infinity)
                    .background(Tokens.Palette.page.ignoresSafeArea())
                    // Content scrolled under the actions fades out rather than being cut off.
                    .overlay(alignment: .top) {
                        LinearGradient(
                            colors: [Tokens.Palette.page.opacity(0), Tokens.Palette.page], startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: Tokens.Space.xl)
                        .offset(y: -Tokens.Space.xl)
                        .allowsHitTesting(false)
                    }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
    }

    private var actionStack: some View {
        VStack(spacing: Tokens.Space.xs) {
            actions
        }
        .frame(maxWidth: Tokens.Size.readableWidth)
    }
}

/// Five dots, the current step's in the accent color.
struct OnboardingStepDots: View {
    let current: OnboardingView.Step

    var body: some View {
        HStack(spacing: Tokens.Space.s) {
            ForEach(OnboardingView.Step.allCases, id: \.self) { step in
                Capsule()
                    .fill(step == current ? Tokens.Palette.accent : Color(uiColor: Tokens.UIPalette.dotOff))
                    .frame(width: step == current ? Tokens.Size.dot * 2 : Tokens.Size.dot, height: Tokens.Size.dot)
            }
        }
        .accessibilityElement()
        .accessibilityLabel(Text("Step \(current.rawValue) of \(OnboardingView.Step.allCases.count)"))
    }
}

/// A rounded `surface` card.
struct OnboardingCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        content
            .padding(Tokens.Space.l)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: Tokens.Radius.card).fill(Tokens.Palette.surface))
    }
}

/// A card of rows with a small header over it and an optional footer under it (a grouped list's
/// section, inside the page's scroll).
struct OnboardingSection<Content: View>: View {
    let header: Text
    let footer: Text?
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Space.s) {
            header
                .font(Tokens.Font.group)
                .foregroundStyle(Tokens.Palette.muted)
                .padding(.horizontal, Tokens.Space.l)
                .accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 0) {
                content
            }
            .padding(.horizontal, Tokens.Space.l)
            .padding(.vertical, Tokens.Space.xs)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: Tokens.Radius.card).fill(Tokens.Palette.surface))
            if let footer {
                footer
                    .font(Tokens.Font.detail)
                    .foregroundStyle(Tokens.Palette.muted)
                    .padding(.horizontal, Tokens.Space.l)
            }
        }
    }
}

struct OnboardingDivider: View {
    var body: some View {
        Rectangle()
            .fill(Tokens.Palette.line)
            .frame(height: Tokens.Size.hairline)
    }
}

/// A symbol and a line (the welcome's preview of the setup, the last step's tip).
struct OnboardingIconRow: View {
    let systemImage: String
    let text: Text

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Tokens.Space.m) {
            Image(systemName: systemImage)
                .font(Tokens.Font.body)
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)  // fits the fixed column
                .foregroundStyle(Tokens.Palette.accent)
                .frame(width: Tokens.Size.stepNumber)
                .accessibilityHidden(true)
            text
                .font(Tokens.Font.body)
                .foregroundStyle(Tokens.Palette.ink)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A numbered setup step: what to turn on and where, why, and an optional action under it.
struct OnboardingSetupStep<Extra: View>: View {
    let number: Int
    let title: Text
    let detail: Text
    let why: Text
    @ViewBuilder let extra: Extra

    var body: some View {
        HStack(alignment: .top, spacing: Tokens.Space.m) {
            Text(verbatim: "\(number)")
                .font(Tokens.Font.group.weight(.semibold))
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)  // fits the fixed circle
                .foregroundStyle(Tokens.Palette.onAccent)
                .frame(width: Tokens.Size.stepNumber, height: Tokens.Size.stepNumber)
                .background(Circle().fill(Tokens.Palette.accent))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Tokens.Space.xs) {
                title
                    .font(Tokens.Font.body.weight(.semibold))
                    .foregroundStyle(Tokens.Palette.ink)
                detail
                    .font(Tokens.Font.detail)
                    .foregroundStyle(Tokens.Palette.ink)
                why
                    .font(Tokens.Font.detail)
                    .foregroundStyle(Tokens.Palette.muted)
                extra
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// The primary action's label: full width, with a spinner while `busy`.
struct OnboardingPrimaryLabel: View {
    let text: Text
    var busy = false

    init(_ text: Text, busy: Bool = false) {
        self.text = text
        self.busy = busy
    }

    var body: some View {
        HStack(spacing: Tokens.Space.s) {
            if busy { ProgressView() }
            text
        }
        .frame(maxWidth: .infinity)
    }
}

/// The primary action: an accent plate the width of the column; disabled, a key plate with
/// muted text.
struct OnboardingPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Tokens.Font.body.weight(.semibold))
            .foregroundStyle(isEnabled ? Tokens.Palette.onAccent : Tokens.Palette.muted)
            .padding(.horizontal, Tokens.Space.l)
            .frame(maxWidth: .infinity, minHeight: Tokens.Size.capsule)
            .background {
                RoundedRectangle(cornerRadius: Tokens.Radius.card)
                    .fill(isEnabled ? Tokens.Palette.accent : Tokens.Palette.key)
            }
            .overlay {
                if configuration.isPressed {
                    RoundedRectangle(cornerRadius: Tokens.Radius.card).fill(Tokens.Palette.scrim)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: Tokens.Radius.card))
    }
}

/// Add a Host Manually: the existing add-host form.
struct OnboardingManualButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text("Add a Host Manually")
                .font(Tokens.Font.body)
                .foregroundStyle(Tokens.Palette.accent)
                .frame(maxWidth: .infinity, minHeight: Tokens.Size.touch)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
