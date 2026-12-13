import SwiftUI
import TrikeSession

/// The pane, window or session being closed, or the window or session being renamed: set one to
/// ask (the close confirmation alert, the rename alert).
struct BlockActionTargets {
    var closing: HostBlock?
    var closingWindow: HostWindow?
    var renamingWindow: HostWindow?
    var renamingSession: HostSession?
    var endingSession: HostSession?
}

/// A session and the host it is on.
struct HostSession: Identifiable {
    let host: HostModel
    let session: SessionSummary
    var id: String { "\(host.id.uuidString)/\(session.id)" }
    /// Its label, else the localized "Session".
    var name: String { session.label.isEmpty ? String(localized: "Session") : session.label }
}

/// A window and the host it is on.
struct HostWindow: Identifiable {
    let host: HostModel
    let window: WindowSummary
    var id: String { "\(host.id.uuidString)/\(window.id)" }
}

/// A block and the host it is on (block IDs can repeat across hosts).
struct HostBlock: Identifiable {
    let host: HostModel
    let block: BlockSummary
    var id: String { "\(host.id.uuidString)/\(block.id)" }
}

extension View {
    /// The close confirmations and the rename alerts for `targets` (from a row's swipe actions or
    /// context menu, or the terminal page's ⋯ menu).
    func blockActionDialogs(_ targets: Binding<BlockActionTargets>) -> some View {
        modifier(BlockActionDialogs(targets: targets)).modifier(WindowActionDialogs(targets: targets))
            .modifier(SessionActionDialogs(targets: targets))
    }
}

/// A window row's actions, as swipe actions or menu items: Rename (the window's label), Mark as
/// Unread (Mark as Read when it is), and Close Tab (a window is a tab on the desktop).
struct WindowActionButtons: View {
    let host: HostModel
    let window: WindowSummary
    @Binding var targets: BlockActionTargets
    /// Swipe actions: no destructive role there (a destructive swipe action animates the row away
    /// before the confirmation), only the red tint.
    var swipe = false

    var body: some View {
        if swipe {
            Button {
                targets.closingWindow = HostWindow(host: host, window: window)
            } label: {
                Label("Close Tab", systemImage: "xmark")
            }
            .tint(Tokens.Palette.danger)
        }
        Button {
            targets.renamingWindow = HostWindow(host: host, window: window)
        } label: {
            Label("Rename", systemImage: "pencil")
        }
        .tint(Tokens.Palette.muted)
        UnreadToggleButton(host: host, window: window)
            .tint(Tokens.Palette.accent)
        if !swipe {
            Divider()
            Button(role: .destructive) {
                targets.closingWindow = HostWindow(host: host, window: window)
            } label: {
                Label("Close Tab", systemImage: "xmark")
            }
        }
    }
}

/// Mark as Unread, or Mark as Read for a window that is unread.
struct UnreadToggleButton: View {
    let host: HostModel
    let window: WindowSummary
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.isUnread(window, on: host) {
            Button {
                model.markRead(window, on: host)
            } label: {
                Label("Mark as Read", systemImage: "envelope.open")
            }
        } else {
            Button {
                model.markUnread(window, on: host)
            } label: {
                Label("Mark as Unread", systemImage: "envelope.badge")
            }
        }
    }
}

/// The window close confirmation and rename alert.
private struct WindowActionDialogs: ViewModifier {
    @Binding var targets: BlockActionTargets
    @Environment(AppModel.self) private var model
    @State private var name = ""

    func body(content: Content) -> some View {
        let closing = Binding(
            get: { targets.closingWindow != nil },
            set: { if !$0 { targets.closingWindow = nil } })
        let renaming = Binding(
            get: { targets.renamingWindow != nil },
            set: { if !$0 { targets.renamingWindow = nil } })
        content
            // An alert, not a confirmation dialog: centred on iPad (a dialog's popover points at
            // whatever view holds the modifier, far from the pane or the row).
            .alert("Close this tab?", isPresented: closing, presenting: targets.closingWindow) { target in
                Button("Close Tab", role: .destructive) {
                    Task { await model.closeWindow(target.window, on: target.host) }
                }
                Button("Cancel", role: .cancel) {}
            } message: { target in
                if target.window.panes.count > 1 {
                    Text("Its \(target.window.panes.count) panes close, and the programs running in them are stopped.")
                } else {
                    Text("The program running in it is stopped.")
                }
            }
            .alert("Rename Tab", isPresented: renaming, presenting: targets.renamingWindow) { target in
                TextField("Name", text: $name)
                Button("Cancel", role: .cancel) {}
                Button("Save") {
                    let label = name
                    Task { await target.host.renameWindow(target.window.id, in: target.window.sessionID, to: label) }
                }
            } message: { _ in
                Text("Leave empty to restore the default name.")
            }
            .onChange(of: targets.renamingWindow?.id) {
                // `label` is nil for Rex's default name (`Window 1a2b3c4d`), which is no name to edit.
                name = targets.renamingWindow?.window.label?.trimmingCharacters(in: .whitespaces) ?? ""
            }
    }
}

/// The pane close confirmation.
private struct BlockActionDialogs: ViewModifier {
    @Binding var targets: BlockActionTargets
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        let closing = Binding(
            get: { targets.closing != nil },
            set: { if !$0 { targets.closing = nil } })
        content
            // An alert: centred on iPad (see the tab's).
            .alert("Close this pane?", isPresented: closing, presenting: targets.closing) { target in
                Button("Close Pane", role: .destructive) {
                    Task { await model.closeBlock(target.block, on: target.host) }
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("The program running in it is stopped.")
            }
    }
}

/// The session rename alert and the End Session confirmation.
private struct SessionActionDialogs: ViewModifier {
    @Binding var targets: BlockActionTargets
    @Environment(AppModel.self) private var model
    @State private var name = ""

    func body(content: Content) -> some View {
        let ending = Binding(
            get: { targets.endingSession != nil },
            set: { if !$0 { targets.endingSession = nil } })
        let renaming = Binding(
            get: { targets.renamingSession != nil },
            set: { if !$0 { targets.renamingSession = nil } })
        content
            // An alert: centred on iPad (see the tab's).
            .alert(
                Text("End session “\(targets.endingSession?.name ?? "")”?"), isPresented: ending,
                presenting: targets.endingSession
            ) { target in
                Button("End Session", role: .destructive) {
                    Task { await model.endSession(target.session.id, on: target.host) }
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Running programs will be stopped.")
            }
            .alert("Rename Session", isPresented: renaming, presenting: targets.renamingSession) { target in
                TextField("Name", text: $name)
                Button("Cancel", role: .cancel) {}
                Button("Save") {
                    let label = name
                    Task { await target.host.renameSession(target.session.id, to: label) }
                }
            } message: { _ in
                Text("Leave empty to restore the default name.")
            }
            .onChange(of: targets.renamingSession?.id) {
                name = targets.renamingSession?.session.label ?? ""
            }
    }
}
