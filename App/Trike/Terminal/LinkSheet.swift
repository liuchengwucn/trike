import SwiftUI
import TrikeSession
import UIKit

/// A link tapped in a terminal, as Ghostty reported it: an OSC 8 hyperlink or a URL
/// it recognized in the text.
struct TerminalLink: Identifiable, Equatable {
    let id = UUID()
    /// The link as the terminal gave it. Terminal content: never logged.
    let text: String
    let kind: TerminalLinkKind
    let url: URL?

    init(_ text: String, kind: TerminalLinkKind) {
        self.text = text
        self.kind = kind
        url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Only http and https links open (in the browser).
    var isWeb: Bool {
        guard let scheme = url?.scheme?.lowercased(), url?.host() != nil else { return false }
        return scheme == "http" || scheme == "https"
    }

    /// A file on the Mac this link names, opened like a tapped path rather than in this sheet:
    /// a `file://` link (OSC 8; the host part ignored) or a path Ghostty detected in the text
    /// (starting with `/` or `~/`). Not a file Ghostty wrote itself: that one is on the phone.
    var path: PathCandidate? {
        switch kind {
        case .ghosttyFile:
            return nil
        case .hyperlink, .detected:
            if let path = PathTap.path(fromFileURL: text) { return PathCandidate(path: path) }
            return kind == .detected ? PathTap.candidate(fromDetectedPath: text) : nil
        }
    }

    /// A web link to this machine's own loopback: on the phone that is the phone, so it is the
    /// Mac's port that is meant (`localhost`, `127.x.x.x`, `[::1]`, `0.0.0.0`).
    var isLocal: Bool {
        guard isWeb, let host = url?.host(percentEncoded: false)?.lowercased() else { return false }
        let bare = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return bare == "localhost" || bare.hasSuffix(".localhost") || bare == "::1" || bare == "0.0.0.0"
            || bare.hasPrefix("127.")
    }
}

/// What kind of link Ghostty reported (its `TerminalOpenURLKind`, kept out of the views).
enum TerminalLinkKind: Equatable {
    /// `.osc8`: an OSC 8 hyperlink; the terminal may have shown other text for it.
    case hyperlink
    /// `.unknown`: a URL Ghostty recognized in the text.
    case detected
    /// `.text` / `.html`: a file Ghostty wrote itself (e.g. a scrollback dump).
    case ghosttyFile
}

/// The sheet for a tapped link: titled with the link (middle-truncated), with Open (http and https
/// only), Copy and Share. A link to the Mac's own loopback (`localhost`) offers Open via Port
/// Forwarding instead of Open: the sheet closes and `openForwarded` gets the link, which the page
/// opens in the in-app browser through a forward to the Mac's port.
struct LinkSheet: View {
    let link: TerminalLink
    let openForwarded: (URL) -> Void

    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(verbatim: link.text)
                        .font(Tokens.Font.mono)
                        .foregroundStyle(Tokens.Palette.ink)
                        .textSelection(.enabled)
                        .lineLimit(6)
                } footer: {
                    if link.kind == .hyperlink {
                        Text("A hyperlink: the terminal may have shown other text for it.")
                    }
                }
                Section {
                    if link.isLocal, let url = link.url {
                        Button {
                            openForwarded(url)
                            dismiss()
                        } label: {
                            Label("Open via Port Forwarding", systemImage: "point.3.connected.trianglepath.dotted")
                        }
                    } else if link.isWeb, let url = link.url {
                        Button {
                            dismiss()
                            openURL(url)
                        } label: {
                            Label("Open", systemImage: "safari")
                        }
                    }
                    Button {
                        UIPasteboard.general.string = link.text
                        dismiss()
                    } label: {
                        Label("Copy", systemImage: "doc.on.doc")
                    }
                    if let url = link.url {
                        ShareLink(item: url) {
                            Label("Share", systemImage: "square.and.arrow.up")
                        }
                    } else {
                        ShareLink(item: link.text) {
                            Label("Share", systemImage: "square.and.arrow.up")
                        }
                    }
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text(verbatim: link.text)
                        .font(Tokens.Font.body.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .accessibilityLabel(Text("Link"))
                        .accessibilityValue(Text(verbatim: link.text))
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
