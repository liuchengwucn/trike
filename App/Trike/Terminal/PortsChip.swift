import SwiftUI
import TrikeSession

/// The open window's listening ports, beside the dock: "localhost:5173 ▸" for one port,
/// a menu of them for several. Choosing one opens it in the in-app browser through a forward.
struct PortsChip: View {
    let ports: [ForwardablePort]
    let open: (ForwardablePort) -> Void

    var body: some View {
        if ports.count == 1, let port = ports.first {
            Button {
                open(port)
            } label: {
                chip(Text(verbatim: "localhost:\(port.port)"))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Open port \(port.port) in the browser"))
            .accessibilityHint(port.process.map { Text(verbatim: $0) } ?? Text(verbatim: ""))
        } else if !ports.isEmpty {
            Menu {
                Section("Listening Ports") {
                    ForEach(ports) { port in
                        Button {
                            open(port)
                        } label: {
                            if let process = port.process {
                                Text(verbatim: "localhost:\(port.port) — \(process)")
                            } else {
                                Text(verbatim: "localhost:\(port.port)")
                            }
                        }
                    }
                }
            } label: {
                chip(Text("\(ports.count) ports"))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Listening Ports"))
            .accessibilityValue(Text("\(ports.count) ports"))
        }
    }

    private func chip(_ title: Text) -> some View {
        FloatingCapsule {
            HStack(spacing: Tokens.Space.xs) {
                Image(systemName: "globe")
                    .font(Tokens.Font.detail.weight(.semibold))
                    .foregroundStyle(Tokens.Palette.accent)
                title
                    .font(Tokens.Font.group.monospacedDigit())
                    .foregroundStyle(Tokens.Palette.ink)
                    .lineLimit(1)
                Image(systemName: "chevron.right")
                    .font(Tokens.Font.detail.weight(.semibold))
                    .foregroundStyle(Tokens.Palette.muted)
            }
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)  // fits the capsule's fixed height
            .padding(.horizontal, Tokens.Space.s)
        }
        .contentShape(Capsule())
    }
}
