import SwiftUI
import TrikeSession

/// Rex servers found on the user's tailnet and not added yet, above the first host.
/// One: its name with Add and Ignore. Several: their count, opening the checklist.
struct DiscoveryBanner: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let found = model.discovery.newRexHosts
        if found.count == 1, let host = found.first {
            HStack(spacing: Tokens.Space.m) {
                mark
                Text("Found Rex on \(host.displayName)")
                    .font(Tokens.Font.detail.weight(.semibold))
                    .foregroundStyle(Tokens.Palette.ink)
                    .lineLimit(2)
                Spacer(minLength: 0)
                button(Text("Ignore"), color: Tokens.Palette.muted) { model.discovery.ignore(host) }
                button(Text("Add"), color: Tokens.Palette.accent) { model.discovery.add(host) }
            }
        } else {
            Button {
                model.showingDiscovery = true
            } label: {
                HStack(spacing: Tokens.Space.m) {
                    mark
                    Text("Found \(found.count) Rex servers")
                        .font(Tokens.Font.detail.weight(.semibold))
                        .foregroundStyle(Tokens.Palette.ink)
                        .lineLimit(2)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(Tokens.Font.detail.weight(.semibold))
                        .foregroundStyle(Tokens.Palette.muted)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: Tokens.Size.touch)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private var mark: some View {
        Image(systemName: "desktopcomputer")
            .font(Tokens.Font.body)
            .foregroundStyle(Tokens.Palette.accent)
            .accessibilityHidden(true)
    }

    private func button(_ title: Text, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            title
                .font(Tokens.Font.detail.weight(.semibold))
                .foregroundStyle(color)
                .frame(minWidth: Tokens.Size.touch, minHeight: Tokens.Size.touch)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
    }
}
