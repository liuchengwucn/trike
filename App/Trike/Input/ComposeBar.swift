import SwiftUI

/// The native input box above the key bar: multi-line, with system dictation, IMEs and
/// autocorrection (a `UITextView`, see `ComposeTextView`). Return is a newline on every keyboard.
/// Tap send (or ⌘↩) = paste + Enter; long-press send = paste only. The text clears once it was
/// sent; the box stays open. 📎 attaches files; a pasted image is uploaded too.
struct ComposeBar: View {
    @Binding var text: String
    /// The terminal can take input now (the send key is greyed out otherwise).
    let canSend: Bool
    /// Whether the text view has the keyboard, so ✎ can focus it again.
    @Binding var focused: Bool
    /// The text view, for send and for the terminal page (✎).
    let textHandle: ComposeTextHandle
    /// Returns whether the text went out; it stays in the box otherwise.
    let onSend: (_ text: String, _ submit: Bool) -> Bool
    let onClose: () -> Void
    /// 📎: the attach dialog.
    let onAttach: () -> Void
    /// A paste while the clipboard holds an image and no text: upload it instead.
    let onPasteImage: () -> Void

    /// Bumped by a long-press send, for its haptic.
    @State private var pastes = 0
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var sendable: Bool { canSend && !text.isEmpty }

    var body: some View {
        HStack(alignment: .bottom, spacing: Tokens.Space.xs) {
            // Close and attach: a floating pill, like the key bar's.
            FloatingCapsule {
                CapsuleButton(systemImage: "xmark", label: "Close Compose Box", action: onClose)
                CapsuleButton(systemImage: "paperclip", label: "Attach", action: onAttach)
            }
            // The text and send: a floating box that grows with the text (one line: a capsule).
            HStack(alignment: .bottom, spacing: 0) {
                ComposeTextView(
                    text: $text, focused: $focused, handle: textHandle, onSubmit: { send(submit: true) },
                    onPasteImage: onPasteImage
                )
                .overlay(alignment: .topLeading) {
                    if text.isEmpty {
                        // On the caret's line: centred in `touch`, as the text view centres it.
                        Text("Type or dictate, then send")
                            .font(Tokens.Font.body)
                            .foregroundStyle(Tokens.Palette.muted)
                            // At accessibility sizes one line holds too little of it.
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                            .frame(minHeight: Tokens.Size.touch - 2 * Tokens.Space.xs)
                            .padding(.vertical, Tokens.Space.xs)
                            .padding(.leading, ComposeTextView.sideInset.left)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                sendKey
            }
            // The send key's target sits `boxInset` from the box's edge all round (concentric).
            .padding(.trailing, Self.boxInset)
            .padding(.vertical, Self.boxInset)
            .frame(minHeight: Tokens.Size.capsule)
            .floatingSurface(RoundedRectangle(cornerRadius: Tokens.Size.capsule / 2, style: .continuous))
        }
        .padding(.horizontal, Tokens.Space.l)
        .padding(.vertical, Tokens.Space.s)
        .sensoryFeedback(.impact, trigger: pastes)
        .onAppear { focused = true }
    }

    /// Above and below the text and the send key, so one line makes a `capsule`-high box.
    private static let boxInset = (Tokens.Size.capsule - Tokens.Size.touch) / 2

    /// Not a `Button`: a button also fires its tap action at the end of a long press, so the two
    /// gestures are made exclusive instead (a long press wins; a shorter touch is a tap).
    private var sendKey: some View {
        Image(systemName: "arrow.up.circle.fill")
            .font(Tokens.Font.display.weight(.regular))
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)  // fits the fixed target
            .foregroundStyle(sendable ? Tokens.Palette.accent : Tokens.Palette.muted)
            .frame(minWidth: Tokens.Size.touch, minHeight: Tokens.Size.touch)
            .contentShape(Rectangle())
            .gesture(
                LongPressGesture(minimumDuration: 0.5)
                    .exclusively(before: TapGesture())
                    .onEnded { gesture in
                        switch gesture {
                        case .first:
                            if send(submit: false) { pastes += 1 }
                        case .second:
                            send(submit: true)
                        }
                    }
            )
            // Disabled (not just untouchable): VoiceOver says so too.
            .disabled(!sendable)
            .accessibilityElement()
            .accessibilityLabel("Send")
            .accessibilityHint("Long-press to paste without Return")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { send(submit: true) }
            .accessibilityAction(named: "Paste Only") { send(submit: false) }
    }

    @discardableResult
    private func send(submit: Bool) -> Bool {
        guard canSend else { return false }
        // Commit any IME composition first and read the view itself: the binding can be stale.
        let committed = textHandle.committedText() ?? text
        guard !committed.isEmpty, onSend(committed, submit) else {
            text = committed
            return false
        }
        textHandle.clear()
        text = ""
        return true
    }
}
