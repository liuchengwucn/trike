import SwiftUI
import UIKit

/// Reaches the compose box's text view at send time: commits any IME composition and reads the
/// text from the view itself (the binding can lag behind marked text), then clears it.
@MainActor
final class ComposeTextHandle {
    fileprivate weak var textView: ComposeUITextView?

    /// The text to send, with any marked (IME) text committed first; nil before the view exists.
    func committedText() -> String? {
        guard let textView else { return nil }
        textView.unmarkText()
        return textView.text ?? ""
    }

    /// Makes the text view first responder now (✎ while the box is open), whatever the binding
    /// says; a failure reports `focused = false` back.
    func focus() {
        guard let textView else { return }
        textView.wantsFocus = true
        textView.focusIfWanted()
    }

    /// Empties the view (the caller empties the binding).
    func clear() {
        guard let textView else { return }
        textView.unmarkText()
        textView.text = ""
        textView.invalidateIntrinsicContentSize()
    }
}

/// A plain `UITextView` for the compose box: Return inserts a newline on every keyboard (a vertical
/// SwiftUI `TextField` ends editing on a hardware Return instead), ⌘Return submits, and it grows
/// from 1 to `maxLines` lines and then scrolls. Dictation and IMEs work as in any text view.
struct ComposeTextView: UIViewRepresentable {
    @Binding var text: String
    /// Whether the view has the keyboard: setting it true makes it first responder, and it follows
    /// the view's own editing state (false once something else, like the terminal, takes over).
    @Binding var focused: Bool
    let handle: ComposeTextHandle
    /// ⌘Return from a hardware keyboard.
    let onSubmit: () -> Void
    /// A paste (⌘V or the edit menu) while the clipboard holds an image and no text: the image is
    /// uploaded instead.
    let onPasteImage: () -> Void

    /// The text's leading and trailing inset in its box.
    static let sideInset = (left: Tokens.Space.m, right: Tokens.Space.xs)

    /// The text's inset for a line `lineHeight` high: one line is centred in `Tokens.Size.touch`
    /// (the box adds the rest of its `capsule` height); a line too tall for that keeps `xs` above
    /// and below.
    static func inset(lineHeight: CGFloat) -> UIEdgeInsets {
        let vertical = max(Tokens.Space.xs, (Tokens.Size.touch - lineHeight) / 2)
        return UIEdgeInsets(top: vertical, left: sideInset.left, bottom: vertical, right: sideInset.right)
    }

    /// Keeps the inset in step with the font (Dynamic Type changes its line height).
    private static func applyInset(_ view: UITextView) {
        let inset = Self.inset(lineHeight: (view.font ?? Tokens.UIFonts.body).lineHeight)
        if view.textContainerInset != inset { view.textContainerInset = inset }
    }

    static let maxLines = 6

    func makeUIView(context: Context) -> ComposeUITextView {
        let view = ComposeUITextView()
        view.delegate = context.coordinator
        view.font = Tokens.UIFonts.body
        view.adjustsFontForContentSizeCategory = true
        view.textColor = Tokens.UIPalette.ink
        view.tintColor = Tokens.UIPalette.accent
        view.backgroundColor = .clear
        Self.applyInset(view)
        view.textContainer.lineFragmentPadding = 0
        view.autocapitalizationType = .none
        view.smartQuotesType = .no
        view.smartDashesType = .no
        view.alwaysBounceVertical = false
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.accessibilityLabel = String(localized: "Type or dictate, then send")
        view.text = text
        handle.textView = view
        return view
    }

    func updateUIView(_ view: ComposeUITextView, context: Context) {
        context.coordinator.parent = self
        Self.applyInset(view)
        view.onSubmit = onSubmit
        view.onPasteImage = onPasteImage
        let coordinator = context.coordinator
        view.onFocusFailed = { [weak coordinator] in coordinator?.focusFailed() }
        handle.textView = view
        // Never overwrite an IME composition in progress; the delegate keeps the binding current.
        if view.markedTextRange == nil, view.text != text {
            view.text = text
        }
        view.wantsFocus = focused
        if focused, !view.isFirstResponder {
            // Not inside the update pass: becoming first responder reports back through the delegate.
            DispatchQueue.main.async { view.focusIfWanted() }
        } else if !focused, view.isFirstResponder {
            DispatchQueue.main.async {
                if !view.wantsFocus { view.resignFirstResponder() }
            }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView view: ComposeUITextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        Self.applyInset(view)
        let lineHeight = (view.font ?? Tokens.UIFonts.body).lineHeight
        let chrome = view.textContainerInset.top + view.textContainerInset.bottom
        let fitted = view.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        // One line is exactly `touch` high (so the box is exactly `capsule`), not a rounding above.
        let oneLine = lineHeight + chrome
        let minHeight = oneLine <= Tokens.Size.touch + 0.5 ? Tokens.Size.touch : ceil(oneLine)
        let maxHeight = ceil(lineHeight * CGFloat(Self.maxLines) + chrome)
        let height = fitted <= minHeight + 0.5 ? minHeight : ceil(fitted)
        return CGSize(width: width, height: min(height, maxHeight))
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: ComposeTextView

        init(parent: ComposeTextView) { self.parent = parent }

        /// Becoming first responder failed: report it, so the next `focused = true` (✎) asks again.
        func focusFailed() {
            // Possibly called during a view update (`didMoveToWindow`).
            DispatchQueue.main.async {
                if self.parent.focused { self.parent.focused = false }
            }
        }

        func textViewDidChange(_ textView: UITextView) {
            parent.text = textView.text ?? ""
            textView.invalidateIntrinsicContentSize()
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            if !parent.focused { parent.focused = true }
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            (textView as? ComposeUITextView)?.wantsFocus = false
            if parent.focused { parent.focused = false }
        }
    }
}

final class ComposeUITextView: UITextView {
    var onSubmit: (() -> Void)?
    var onPasteImage: (() -> Void)?
    /// `becomeFirstResponder()` failed while in a window.
    var onFocusFailed: (() -> Void)?
    /// Focus was asked for; taken once the view is in a window.
    var wantsFocus = false

    private lazy var submitCommand: UIKeyCommand = {
        let command = UIKeyCommand(title: String(localized: "Send"), action: #selector(submit), input: "\r", modifierFlags: .command)
        // Text input (and the system) would otherwise get ⌘Return first.
        command.wantsPriorityOverSystemBehavior = true
        return command
    }()

    override var keyCommands: [UIKeyCommand]? {
        (super.keyCommands ?? []) + [submitCommand]
    }

    @objc private func submit() { onSubmit?() }

    /// An image without text on the clipboard goes to the Mac as a file (its path is typed into
    /// the terminal) rather than into the box; text wins (`Attachments.pasteUploadsImage`).
    override func paste(_ sender: Any?) {
        if let onPasteImage, Attachments.pasteUploadsImage {
            onPasteImage()
            return
        }
        super.paste(sender)
    }

    /// Paste shows in the edit menu for an image alone too.
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)), onPasteImage != nil, Attachments.pasteUploadsImage { return true }
        return super.canPerformAction(action, withSender: sender)
    }

    func focusIfWanted() {
        guard wantsFocus, window != nil, !isFirstResponder else { return }
        guard becomeFirstResponder() else {
            wantsFocus = false
            onFocusFailed?()
            return
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        focusIfWanted()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // A new line scrolls the caret into view before the box has grown to fit it; once the
        // text fits again, show it from the top instead of one line scrolled off.
        let top = -adjustedContentInset.top
        if contentSize.height <= bounds.height + 0.5, contentOffset.y != top {
            contentOffset.y = top
        }
    }
}
