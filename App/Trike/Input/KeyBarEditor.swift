import SwiftUI
import TrikeSession

// Settings → Keyboard → Key Bar: the groups (on or off, order, expanded or collapsed),
// each group's keys (shown or hidden, order), the user's own shortcuts, the dock's mic
// (hold to talk), and a reset.

/// The key bar's configuration while the editor is open. Every change is saved at once
/// (`KeyBarConfig.encode()` under `KeyBarConfig.defaultsKey`) and announced
/// (`KeyBarConfig.changed`), so an open key bar reloads it.
@MainActor @Observable
final class KeyBarEditorModel {
    private(set) var config: KeyBarConfig
    /// False: the saved configuration cannot be read (`KeyBarConfig.tryDecode`). `config` is then
    /// the default, shown read-only, and nothing is saved over the unreadable one until a reset.
    private(set) var readable: Bool

    init() {
        var loaded = KeyBarConfig.tryDecode(UserDefaults.standard.string(forKey: KeyBarConfig.defaultsKey))
        #if DEBUG
            if DebugLaunch.current.keyBar.contains("unreadable") { loaded = nil }
        #endif
        config = loaded ?? .default
        readable = loaded != nil
        // An older or hand-edited configuration without the custom group: add it (off) here so New
        // Shortcut can be reached; it is saved with the next change.
        if readable, !config.groups.contains(where: { $0.id == Self.customID }) {
            config.groups.append(KeyGroup(id: Self.customID, title: "Custom", keys: [], enabled: false))
        }
    }

    /// Whether a reset would change anything.
    var canReset: Bool { !readable || config != .default }

    func group(_ id: String) -> KeyGroup? {
        config.groups.first { $0.id == id }
    }

    func update(_ change: (inout KeyBarConfig) -> Void) {
        guard readable else { return }
        var next = config
        change(&next)
        guard next != config else { return }
        config = next
        save()
    }

    func updateGroup(_ id: String, _ change: (inout KeyGroup) -> Void) {
        update { config in
            guard let index = config.groups.firstIndex(where: { $0.id == id }) else { return }
            change(&config.groups[index])
        }
    }

    /// Appends a recorded shortcut to the custom group (made if it is missing) and turns the group on.
    func addShortcut(_ chord: Chord) {
        update { config in
            if !config.groups.contains(where: { $0.id == Self.customID }) {
                config.groups.append(KeyGroup(id: Self.customID, title: "Custom", keys: [], enabled: false))
            }
            guard let index = config.groups.firstIndex(where: { $0.id == Self.customID }) else { return }
            config.groups[index].keys.append(.chord(chord))
            config.groups[index].enabled = true
        }
    }

    /// Back to `KeyBarConfig.default`; this also replaces an unreadable saved configuration.
    func reset() {
        config = .default
        readable = true
        save()
    }

    private func save() {
        config.save(to: UserDefaults.standard)
        NotificationCenter.default.post(name: KeyBarConfig.changed, object: nil)
    }

    /// The group that holds the user's recorded shortcuts.
    static let customID = "custom"
}

extension KeyGroup {
    /// Moves keys; a hidden key stays hidden.
    fileprivate mutating func moveKeys(fromOffsets source: IndexSet, toOffset destination: Int) {
        var entries = keyEntries
        entries.move(fromOffsets: source, toOffset: destination)
        keyEntries = entries
    }

    /// Removes keys; the others keep their visibility.
    fileprivate mutating func removeKeys(atOffsets offsets: IndexSet) {
        var entries = keyEntries
        entries.remove(atOffsets: offsets)
        keyEntries = entries
    }

    fileprivate mutating func toggleHidden(_ index: Int) {
        if hidden.contains(index) { hidden.remove(index) } else { hidden.insert(index) }
    }

    /// Each key with whether it is hidden, in order (`hidden` holds indexes, which a move or a
    /// removal has to carry along).
    private var keyEntries: [(key: BarKey, hidden: Bool)] {
        get { keys.indices.map { (keys[$0], hidden.contains($0)) } }
        set {
            keys = newValue.map(\.key)
            hidden = Set(newValue.indices.filter { newValue[$0].hidden })
        }
    }

    /// The title in the user's language (built-in groups) or as typed.
    @MainActor var displayTitle: String { KeyBar.title(of: self) }
}

// MARK: - Groups

/// The group list: each group's switch, title, how many of its keys show, and whether it is
/// expanded; Edit reorders the groups. Below, Reset Key Bar.
struct KeyBarEditorView: View {
    @State private var model = KeyBarEditorModel()
    @State private var editMode: EditMode = .inactive
    @State private var confirmingReset = false
    /// A group opened without a tap (the DEBUG launch keys).
    @State private var openedGroupID: String?

    var body: some View {
        List {
            if !model.readable {
                Section {
                    Label {
                        Text("The saved key bar can't be read, so the default is shown. Reset the key bar to edit it.")
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(Tokens.Palette.amber)
                    }
                }
            }
            Section {
                ForEach(model.config.groups) { group in
                    KeyGroupRow(model: model, group: group)
                }
                .onMove(perform: model.readable ? { moveGroups(from: $0, to: $1) } : nil)
            } header: {
                Text("Groups")
            } footer: {
                Text("Turned-on groups appear in the key bar. A collapsed group shows as one key that opens its keys.")
            }
            .disabled(!model.readable)
            Section {
                Toggle(isOn: Binding(get: { model.config.voice }, set: { on in model.update { $0.voice = on } })) {
                    Label("Hold to Talk", systemImage: "mic")
                }
            } footer: {
                Text("Shows the mic at the bottom of the terminal page. Hold it to dictate; the text goes into the compose box for you to check and send. Speech is recognized on this device only.")
            }
            .disabled(!model.readable)
            Section {
                Button("Reset Key Bar", role: .destructive) { confirmingReset = true }
                    .disabled(!model.canReset)
            }
        }
        .environment(\.editMode, $editMode)
        .navigationTitle("Key Bar")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { editItem }
        .navigationDestination(item: $openedGroupID) { id in
            KeyGroupView(model: model, groupID: id)
        }
        .confirmationDialog("Reset the key bar?", isPresented: $confirmingReset, titleVisibility: .visible) {
            Button("Reset Key Bar", role: .destructive) {
                editMode = .inactive
                model.reset()
            }
        } message: {
            Text("Groups, their order and which keys show go back to the default. Your own shortcuts are deleted.")
        }
        #if DEBUG
            .onAppear {
                let flags = DebugLaunch.current.keyBar
                if flags.contains("new-shortcut") {
                    openedGroupID = KeyBarEditorModel.customID
                } else if let flag = flags.first(where: { $0.hasPrefix("group=") }) {
                    openedGroupID = String(flag.dropFirst("group=".count))
                }
            }
        #endif
    }

    @ToolbarContentBuilder private var editItem: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            ListEditButton(editMode: $editMode)
                .disabled(!model.readable)
        }
    }

    private func moveGroups(from source: IndexSet, to destination: Int) {
        model.update { $0.groups.move(fromOffsets: source, toOffset: destination) }
    }
}

/// One group: its switch (a check circle, so the row can still open the group), title, "n of m
/// keys", and Expanded or Collapsed.
private struct KeyGroupRow: View {
    let model: KeyBarEditorModel
    let group: KeyGroup

    var body: some View {
        HStack(spacing: Tokens.Space.m) {
            Toggle(isOn: Binding(get: { group.enabled }, set: { on in model.updateGroup(group.id) { $0.enabled = on } })) {
                Text(verbatim: group.displayTitle)
            }
            .toggleStyle(CheckCircleToggleStyle())
            NavigationLink {
                KeyGroupView(model: model, groupID: group.id)
            } label: {
                HStack(spacing: Tokens.Space.s) {
                    VStack(alignment: .leading, spacing: Tokens.Space.xs / 2) {
                        Text(verbatim: group.displayTitle)
                            .font(Tokens.Font.body)
                            .foregroundStyle(group.enabled ? Tokens.Palette.ink : Tokens.Palette.muted)
                        Text(Self.count(group))
                            .font(Tokens.Font.detail)
                            .foregroundStyle(Tokens.Palette.muted)
                    }
                    Spacer(minLength: Tokens.Space.s)
                    (group.expanded ? Text("Expanded") : Text("Collapsed"))
                        .font(Tokens.Font.body)
                        .foregroundStyle(Tokens.Palette.muted)
                }
                .padding(.vertical, Tokens.Space.xs)
                .accessibilityElement(children: .combine)
            }
        }
    }

    /// "4 of 12 keys", or "No keys".
    static func count(_ group: KeyGroup) -> String {
        guard !group.keys.isEmpty else { return String(localized: "No keys") }
        return String(localized: "\(group.visibleKeys.count) of \(group.keys.count) keys")
    }
}

/// A switch drawn as a check circle, for a row that does something else when tapped. VoiceOver
/// gets a standard switch.
private struct CheckCircleToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            CheckCircle(isOn: configuration.isOn)
        }
        .buttonStyle(.borderless)
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }
        }
    }

    /// Accent while on, muted while off or disabled.
    private struct CheckCircle: View {
        let isOn: Bool
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                .font(Tokens.Font.title)
                .foregroundStyle(isOn && isEnabled ? Tokens.Palette.accent : Tokens.Palette.muted)
                .padding(.vertical, Tokens.Space.s)
                .contentShape(Rectangle())
        }
    }
}

/// Edit / Done for a list's own edit mode (each page keeps its own, so a pushed page does not
/// start out editing).
private struct ListEditButton: View {
    @Binding var editMode: EditMode

    var body: some View {
        Button(editMode.isEditing ? LocalizedStringKey("Done") : LocalizedStringKey("Edit")) {
            withAnimation { editMode = editMode.isEditing ? .inactive : .active }
        }
        .fontWeight(editMode.isEditing ? .semibold : nil)
    }
}

// MARK: - One group

/// One group's keys: tap one to show or hide it, Edit to reorder them, and the Expanded switch.
/// The custom group also records new shortcuts and deletes them.
struct KeyGroupView: View {
    let model: KeyBarEditorModel
    let groupID: String
    @State private var editMode: EditMode = .inactive
    @State private var recording = false

    private var isCustom: Bool { groupID == KeyBarEditorModel.customID }

    var body: some View {
        Group {
            if let group = model.group(groupID) {
                list(group)
                    .navigationTitle(Text(verbatim: group.displayTitle))
            } else {
                ContentUnavailableView("No Such Group", systemImage: "keyboard")
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $recording) {
            NewShortcutSheet { model.addShortcut($0) }
        }
        #if DEBUG
            .onAppear {
                if isCustom, DebugLaunch.current.keyBar.contains("new-shortcut") { recording = true }
            }
        #endif
    }

    private func list(_ group: KeyGroup) -> some View {
        List {
            Section {
                Toggle(
                    "Show Expanded",
                    isOn: Binding(get: { group.expanded }, set: { on in model.updateGroup(groupID) { $0.expanded = on } }))
            } footer: {
                Text("An expanded group shows its keys on the bar; a collapsed one shows as one key that opens them.")
            }
            Section {
                ForEach(KeyEntry.entries(of: group)) { entry in
                    KeyRow(key: entry.key, visible: !group.hidden.contains(entry.index)) {
                        model.updateGroup(groupID) { $0.toggleHidden(entry.index) }
                    }
                }
                .onMove { source, destination in
                    model.updateGroup(groupID) { $0.moveKeys(fromOffsets: source, toOffset: destination) }
                }
                .onDelete(perform: isCustom ? { delete($0) } : nil)
                if isCustom {
                    Button {
                        recording = true
                    } label: {
                        Label("New Shortcut", systemImage: "plus")
                    }
                    .disabled(editMode.isEditing)
                }
            } header: {
                Text("Keys")
            } footer: {
                if isCustom {
                    Text("Tap a shortcut to show or hide it. Swipe left to delete it; tap Edit to reorder.")
                } else {
                    Text("Tap a key to show or hide it. Tap Edit to reorder.")
                }
            }
        }
        .environment(\.editMode, $editMode)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                ListEditButton(editMode: $editMode)
                    // The custom group's Edit also deletes, so one shortcut is enough.
                    .disabled(isCustom ? group.keys.isEmpty : group.keys.count < 2)
            }
        }
    }

    private func delete(_ offsets: IndexSet) {
        model.updateGroup(groupID) { $0.removeKeys(atOffsets: offsets) }
    }
}

/// A key of a group with an identity that survives a move: the key and which of its copies it is.
private struct KeyEntry: Identifiable {
    struct ID: Hashable {
        let key: BarKey
        let copy: Int
    }
    let id: ID
    let index: Int
    var key: BarKey { id.key }

    static func entries(of group: KeyGroup) -> [KeyEntry] {
        var copies: [BarKey: Int] = [:]
        return group.keys.enumerated().map { index, key in
            let copy = copies[key, default: 0]
            copies[key] = copy + 1
            return KeyEntry(id: ID(key: key, copy: copy), index: index)
        }
    }
}

/// A key in a group: its cap as the bar draws it, its name, and a checkmark while it shows.
private struct KeyRow: View {
    let key: BarKey
    let visible: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: Tokens.Space.m) {
                KeyCap(key: key, ink: visible ? Tokens.Palette.ink : Tokens.Palette.muted)
                    .frame(maxWidth: KeyCap.column, alignment: .leading)
                    .frame(width: KeyCap.column, alignment: .leading)
                if let name = KeyCap.name(of: key) {
                    Text(verbatim: name)
                        .font(Tokens.Font.body)
                        .foregroundStyle(visible ? Tokens.Palette.ink : Tokens.Palette.muted)
                        .lineLimit(1)
                }
                Spacer(minLength: Tokens.Space.s)
                Image(systemName: "checkmark")
                    .font(Tokens.Font.group)
                    .foregroundStyle(Tokens.Palette.accent)
                    .opacity(visible ? 1 : 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // Every separator starts under the caps (not under a name where the cap is a glyph).
        .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
        // VoiceOver gets a switch that speaks whether the key shows.
        .accessibilityRepresentation {
            Toggle(isOn: Binding(get: { visible }, set: { _ in toggle() })) {
                Text(verbatim: KeyCap.spoken(key))
            }
        }
        .accessibilityHint(Text("Shows or hides this key on the bar."))
    }
}

/// A key cap as the bar draws it (its glyph, label or chord on a plate), for the editor's rows.
struct KeyCap: View {
    let key: BarKey
    var ink: Color = Tokens.Palette.ink
    var fill: Color = Tokens.Palette.key

    /// A plate on the bar is the key's height less a margin above and below.
    static let plateHeight = Tokens.Size.key - 2 * Tokens.Space.xs
    /// The caps' column in a group's rows, so the names line up: wide enough for a generated chord
    /// such as `C-M-S-PgDn`; a longer label is shortened in the middle.
    static let column = 2 * Tokens.Size.touch + Tokens.Space.l

    var body: some View {
        KeyFace(key: key)
            .foregroundStyle(ink)
            .padding(.horizontal, Tokens.Space.s)
            .frame(minWidth: Tokens.Size.touch, minHeight: Self.plateHeight)
            .background(fill, in: RoundedRectangle(cornerRadius: Tokens.Radius.key, style: .continuous))
    }

    /// What VoiceOver calls the key (`KeyButton`'s name for it).
    static func spoken(_ key: BarKey) -> String {
        KeyButton.face(for: key).1
    }

    /// The name next to a cap, nil where the cap says it already (a character, an F key). A
    /// shortcut with a label of its own is named by its keys.
    static func name(of key: BarKey) -> String? {
        switch key {
        case .text, .function: nil
        case .chord(let chord):
            KeyButton.spoken(Chord(ctrl: chord.ctrl, alt: chord.alt, shift: chord.shift, key: chord.key))
        default: spoken(key)
        }
    }
}

/// A key's glyph, label or chord, in the bar's type.
private struct KeyFace: View {
    let key: BarKey

    var body: some View {
        switch KeyButton.face(for: key).0 {
        case .symbol(let name):
            Image(systemName: name).font(Tokens.Font.group)
        case .text(let text):
            Text(verbatim: text)
                .font(text.count == 1 ? Tokens.Font.body.weight(.medium) : Tokens.Font.group)
                .lineLimit(1)
        case .chord(let text):
            Text(verbatim: text)
                .font(Tokens.Font.mono.weight(.medium))
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}

// MARK: - New shortcut

/// Records a shortcut: any of Control, Option and Shift plus one key (from the grid, or a letter,
/// digit or symbol typed into the character field), and an optional label.
private struct NewShortcutSheet: View {
    let save: (Chord) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var label = ""
    @State private var ctrl = false
    @State private var alt = false
    @State private var shift = false
    /// The chosen key: one of `gridKeys`, or `.text` of the typed character.
    @State private var key: BarKey?
    @State private var character = ""

    /// The keys the grid offers, four to a row.
    private static let gridKeys: [BarKey] = [
        .esc, .tab, .enter, .backspace, .up, .down, .left, .right, .home, .end, .pageUp, .pageDown,
    ]

    private var chord: Chord? {
        guard let key else { return nil }
        let trimmed = label.trimmingCharacters(in: .whitespaces)
        return Chord(ctrl: ctrl, alt: alt, shift: shift, key: key, label: trimmed.isEmpty ? nil : trimmed)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    preview
                }
                Section {
                    TextField(
                        "Label", text: $label,
                        prompt: chord.map { Text(verbatim: $0.generatedLabel) } ?? Text("Label"))
                        .autocorrectionDisabled()
                } footer: {
                    Text("Leave empty to name the shortcut after its keys.")
                }
                Section {
                    modifiers
                    grid
                    characterField
                } header: {
                    Text("Keys")
                } footer: {
                    VStack(alignment: .leading, spacing: Tokens.Space.xs) {
                        Text("Choose any modifiers, then one key.")
                        if controlDoesNothing {
                            Text("Control doesn't change this key.")
                                .foregroundStyle(Tokens.Palette.amber)
                        }
                    }
                }
            }
            .navigationTitle("New Shortcut")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        if let chord { save(chord) }
                        dismiss()
                    }
                    .disabled(chord == nil)
                }
            }
            .onChange(of: character) { _, typed in
                // One character: a new one replaces the old.
                if typed.count > 1, let last = typed.last {
                    character = String(last)
                    return
                }
                if typed.isEmpty {
                    if case .text = key { key = nil }
                } else {
                    key = .text(typed)
                }
            }
        }
        #if DEBUG
            .onAppear {
                let flags = DebugLaunch.current.keyBar
                if flags.contains("recorded") {
                    ctrl = true
                    character = "r"
                } else if let flag = flags.first(where: { $0.hasPrefix("recorded=") }) {
                    ctrl = true
                    character = String(flag.dropFirst("recorded=".count).prefix(1))
                }
            }
        #endif
    }

    /// Control is on but leaves the typed character as it is (xterm has no control code for it).
    private var controlDoesNothing: Bool {
        guard ctrl, let key, case .text = key else { return false }
        return KeyEncoding.bytes(for: key, ctrl: true, alt: alt, shift: shift)
            == KeyEncoding.bytes(for: key, ctrl: false, alt: alt, shift: shift)
    }

    /// The key the shortcut makes, as the bar will show it, and what it sends.
    private var preview: some View {
        HStack(spacing: Tokens.Space.m) {
            if let chord {
                KeyCap(key: .chord(chord))
                Spacer(minLength: Tokens.Space.s)
                Text(verbatim: KeyCap.name(of: .chord(chord)) ?? "")
                    .font(Tokens.Font.detail)
                    .foregroundStyle(Tokens.Palette.muted)
                    .multilineTextAlignment(.trailing)
            } else {
                KeyCap(key: .text(" "), ink: Tokens.Palette.muted)
                    .accessibilityHidden(true)
                Text("Choose a key below.")
                    .font(Tokens.Font.detail)
                    .foregroundStyle(Tokens.Palette.muted)
                Spacer(minLength: 0)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var modifiers: some View {
        HStack(spacing: Tokens.Space.s) {
            ModifierChip(title: "Control", symbol: "control", isOn: $ctrl)
            ModifierChip(title: "Option", symbol: "option", isOn: $alt)
            ModifierChip(title: "Shift", symbol: "shift", isOn: $shift)
        }
        .padding(.vertical, Tokens.Space.xs)
        .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
    }

    /// Around a key-high plate, up to a 44 pt target.
    fileprivate static let targetInset = (Tokens.Size.touch - Tokens.Size.key) / 2

    private var grid: some View {
        LazyVGrid(
            columns: Array(repeating: GridItem(.flexible(), spacing: Tokens.Space.s), count: 4),
            spacing: Tokens.Space.s
        ) {
            ForEach(Self.gridKeys, id: \.self) { gridKey in
                Button {
                    character = ""
                    key = gridKey
                } label: {
                    KeyFace(key: gridKey)
                        .frame(maxWidth: .infinity, minHeight: Tokens.Size.key)
                        .foregroundStyle(key == gridKey ? Tokens.Palette.onAccent : Tokens.Palette.ink)
                        .background(
                            key == gridKey ? Tokens.Palette.accent : Tokens.Palette.key,
                            in: RoundedRectangle(cornerRadius: Tokens.Radius.key, style: .continuous))
                        .padding(.vertical, Self.targetInset)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(KeyCap.spoken(gridKey))
                .accessibilityAddTraits(key == gridKey ? .isSelected : [])
            }
        }
        .padding(.vertical, Tokens.Space.xs)
    }

    /// A letter, digit or symbol: chosen by typing it.
    private var characterField: some View {
        let chosen: Bool
        if case .text = key { chosen = true } else { chosen = false }
        return LabeledContent {
            TextField("Character", text: $character, prompt: Text(verbatim: "a 1 /"))
                .font(Tokens.Font.body.monospaced())
                .multilineTextAlignment(.center)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .foregroundStyle(chosen ? Tokens.Palette.onAccent : Tokens.Palette.ink)
                .frame(width: 2 * Tokens.Size.touch, height: Tokens.Size.key)
                .background(
                    chosen ? Tokens.Palette.accent : Tokens.Palette.key,
                    in: RoundedRectangle(cornerRadius: Tokens.Radius.key, style: .continuous))
        } label: {
            Text("Letter, Digit or Symbol")
        }
    }
}

/// Control, Option or Shift in the recorder: on, the accent plate.
private struct ModifierChip: View {
    let title: LocalizedStringKey
    let symbol: String
    @Binding var isOn: Bool

    var body: some View {
        Button {
            isOn.toggle()
        } label: {
            HStack(spacing: Tokens.Space.xs) {
                Image(systemName: symbol)
                    .accessibilityHidden(true)
                Text(title)
            }
                .font(Tokens.Font.group)
                .lineLimit(1)
                .frame(maxWidth: .infinity, minHeight: Tokens.Size.key)
                .foregroundStyle(isOn ? Tokens.Palette.onAccent : Tokens.Palette.ink)
                .background(
                    isOn ? Tokens.Palette.accent : Tokens.Palette.key,
                    in: RoundedRectangle(cornerRadius: Tokens.Radius.key, style: .continuous))
                .padding(.vertical, NewShortcutSheet.targetInset)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // VoiceOver gets a switch that speaks whether the modifier is on.
        .accessibilityRepresentation {
            Toggle(isOn: $isOn) { Text(title) }
        }
    }
}
