import SwiftUI

/// Above the dock while the mic is held: the text as it is recognized, and what a
/// release does (insert, or cancel once the finger slid up); or why nothing is heard (the
/// language has no on-device recognition, recognition is unavailable or restricted).
struct VoiceOverlay: View {
    let voice: VoiceInput

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Space.xs) {
            switch voice.state {
            case .unsupported(let language):
                message(String(localized: "On-device recognition isn't available for \(language)"))
            case .failed:
                message(String(localized: "Speech recognition isn't available right now."))
            case .restricted:
                message(String(localized: "Speech recognition is restricted on this device."))
            default:
                listening
            }
        }
        .padding(.horizontal, Tokens.Space.l)
        .padding(.vertical, Tokens.Space.m)
        .frame(maxWidth: Tokens.Size.readableWidth, alignment: .leading)
        .floatingSurface(RoundedRectangle(cornerRadius: Tokens.Radius.card, style: .continuous))
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.updatesFrequently)
    }

    @ViewBuilder private var listening: some View {
        let cancels = voice.releaseCancels
        HStack(spacing: Tokens.Space.s) {
            Image(systemName: cancels ? "xmark.circle.fill" : "waveform")
                .font(Tokens.Font.detail.weight(.semibold))
                .foregroundStyle(cancels ? Tokens.Palette.danger : Tokens.Palette.accent)
                .symbolEffect(.variableColor.iterative, isActive: !cancels && voice.state == .listening)
                .accessibilityHidden(true)
            (cancels ? Text("Release to cancel") : Text("Release to insert, slide up to cancel"))
            .font(Tokens.Font.detail.weight(.semibold))
            .foregroundStyle(cancels ? Tokens.Palette.danger : Tokens.Palette.muted)
        }
        // The newest words stay in view: a long dictation loses its start, not its end.
        Group {
            if voice.text.isEmpty {
                Text("Listening…")
                    .foregroundStyle(Tokens.Palette.muted)
            } else {
                Text(verbatim: voice.text)
                    .foregroundStyle(cancels ? Tokens.Palette.muted : Tokens.Palette.ink)
            }
        }
        .font(Tokens.Font.body)
        .lineLimit(4)
        .truncationMode(.head)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func message(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Tokens.Space.s) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(Tokens.Font.detail.weight(.semibold))
                .foregroundStyle(Tokens.Palette.amber)
                .accessibilityHidden(true)
            Text(verbatim: text)
                .font(Tokens.Font.detail)
                .foregroundStyle(Tokens.Palette.ink)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
