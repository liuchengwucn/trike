import GameController
import SwiftUI

/// The terminal page's dock, shown while the software keyboard is down: Keyboard (the
/// focused pane takes the keyboard), Return, the compose box, and Attach (files for the focused
/// pane). With a hardware keyboard it stays, for what such a keyboard may lack: Esc in
/// place of Keyboard (pointless there), Return, the compose box, Attach and Paste (an image alone
/// on the clipboard is uploaded, as the key bar's paste does). Both have the mic (hold to talk)
/// unless the key bar editor hid it.
struct Dock: View {
    let canSend: Bool
    let hardwareKeyboard: Bool
    /// The mic's recognizer; nil hides the mic.
    let voice: VoiceInput?
    let showKeyboard: () -> Void
    let sendEscape: () -> Void
    let sendReturn: () -> Void
    let compose: () -> Void
    let attach: () -> Void
    let paste: () -> Void
    /// A held mic was released with text: into the compose box.
    let dictated: (String) -> Void
    /// The mic was pressed without microphone or speech recognition access.
    let voiceDenied: () -> Void

    var body: some View {
        FloatingCapsule(label: "Terminal Controls") {
            if hardwareKeyboard {
                CapsuleButton(systemImage: "escape", label: "Escape", action: sendEscape)
                    .disabled(!canSend)
            } else {
                CapsuleButton(systemImage: "keyboard", label: "Show Keyboard", action: showKeyboard)
            }
            CapsuleButton(systemImage: "return", label: "Return", action: sendReturn)
                .disabled(!canSend)
            CapsuleButton(systemImage: "square.and.pencil", label: "Compose", action: compose)
            if let voice {
                MicButton(voice: voice, dictated: dictated, denied: voiceDenied)
            }
            CapsuleButton(systemImage: "paperclip", label: "Attach", action: attach)
            if hardwareKeyboard {
                CapsuleButton(systemImage: "doc.on.clipboard", label: "Paste", action: paste)
                    .disabled(!canSend)
            }
        }
    }
}

/// Hold to talk: a press starts listening (with a haptic), a release puts the text into the
/// compose box, and a release after sliding up more than `cancelDistance` drops it. A press without
/// the permissions shows why (`denied`) when it lifts. VoiceOver: activating starts, activating
/// again finishes.
private struct MicButton: View {
    let voice: VoiceInput
    let dictated: (String) -> Void
    let denied: () -> Void

    /// The press is under way (reset by SwiftUI when the gesture ends or is cancelled).
    @GestureState private var pressing = false
    /// This press started the voice input and has not been ended yet.
    @State private var held = false

    static let cancelDistance: CGFloat = 60

    private var active: Bool { voice.state == .listening || voice.state == .finishing }

    var body: some View {
        Image(systemName: active ? "mic.fill" : "mic")
            .font(Tokens.Font.body.weight(.semibold))
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)  // fits the fixed plate
            .foregroundStyle(active ? (voice.releaseCancels ? Tokens.Palette.danger : Tokens.Palette.accent) : Tokens.Palette.ink)
            .frame(width: Tokens.Size.touch, height: Tokens.Size.touch)
            .background {
                if active { Circle().fill(Tokens.Palette.keyOn) }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .updating($pressing) { _, pressing, _ in pressing = true }
                    .onChanged { value in
                        if !held {
                            held = true
                            voice.start(locale: VoiceInput.preferredLocale())
                        }
                        let cancels = value.translation.height < -Self.cancelDistance
                        if voice.releaseCancels != cancels { voice.releaseCancels = cancels }
                    }
                    .onEnded { value in
                        held = false
                        release(cancelled: value.translation.height < -Self.cancelDistance)
                    }
            )
            // The gesture was cancelled (a system alert, a call): `onEnded` never comes.
            .onChange(of: pressing) { _, now in
                guard !now, held else { return }
                held = false
                voice.cancel()
            }
            // The dock went (the keyboard came up, the mic was hidden): a press ends with it; a
            // release already under way still delivers its text.
            .onDisappear {
                held = false
                if voice.state != .finishing { voice.cancel() }
            }
            .sensoryFeedback(.impact, trigger: voice.state == .listening) { _, now in now }
            .sensoryFeedback(.selection, trigger: voice.releaseCancels) { _, now in now }
            .accessibilityElement()
            .accessibilityLabel(Text("Hold to Talk"))
            .accessibilityHint(Text("Double-tap to start dictating, and again to put the text in the compose box."))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction {
                if voice.state == .listening {
                    release(cancelled: false)
                } else {
                    voice.start(locale: VoiceInput.preferredLocale())
                    // Not listening: the alert, or the message for a moment.
                    if voice.state != .listening { release(cancelled: false) }
                }
            }
    }

    private func release(cancelled: Bool) {
        switch voice.state {
        case .listening:
            if cancelled {
                voice.cancel()
            } else {
                Task {
                    let text = await voice.finish()
                    if !text.isEmpty { dictated(text) }
                }
            }
        case .denied:
            voice.cancel()
            denied()
        case .unsupported, .failed, .restricted:
            voice.dismissMessageLater()
        case .asking, .finishing, .idle:
            // Asking: the prompts carry on by themselves; the next press listens.
            break
        }
    }
}

/// Whether a hardware keyboard is attached (`GCKeyboard`), followed through its connect and
/// disconnect notifications.
@MainActor
@Observable
final class HardwareKeyboard {
    private(set) var attached = TrikeTerminalView.hardwareKeyboardAttached
    @ObservationIgnored nonisolated(unsafe) private var observers: [any NSObjectProtocol] = []

    init() {
        let center = NotificationCenter.default
        for name in [Notification.Name.GCKeyboardDidConnect, .GCKeyboardDidDisconnect] {
            observers.append(
                center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.update() }
                })
        }
    }

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    private func update() {
        let now = TrikeTerminalView.hardwareKeyboardAttached
        if now != attached { attached = now }
    }
}

/// Whether a keyboard (software, or the accessory bar over a hardware one) covers the bottom of the
/// app's window, and where its top edge is in that window's coordinates (SwiftUI's `.global`),
/// followed through the keyboard notifications. The notifications give screen coordinates, which
/// differ from the window's in Stage Manager, Split View and Slide Over.
@MainActor
@Observable
final class KeyboardPresence {
    private(set) var up = false
    /// The keyboard's top edge in the key window's coordinates while it overlaps that window.
    private(set) var top: CGFloat?
    @ObservationIgnored nonisolated(unsafe) private var observers: [any NSObjectProtocol] = []

    init() {
        let center = NotificationCenter.default
        observers.append(
            center.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main) {
                [weak self] note in
                let frame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
                MainActor.assumeIsolated { self?.update(frame) }
            })
        observers.append(
            center.addObserver(forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated { self?.update(nil) }
            })
    }

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    /// The app's key window in its foreground scene.
    private static var keyWindow: UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        return scene?.keyWindow ?? scene?.windows.first
    }

    private func update(_ frame: CGRect?) {
        var newTop: CGFloat?
        if let frame, frame.height > 0, let window = Self.keyWindow {
            let local = window.convert(frame, from: window.screen.coordinateSpace)
            if local.intersects(window.bounds) { newTop = local.minY }
        }
        if newTop != top { top = newTop }
        let isUp = newTop != nil
        if isUp != up { up = isUp }
    }
}
