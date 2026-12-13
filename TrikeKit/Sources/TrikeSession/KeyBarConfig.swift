import Foundation

// The key bar: its keys, groups and saved configuration, the bytes a key sends,
// and the timing of sticky modifiers, key repeat and the joystick. Pure: the app draws the bar.

/// One key on the bar.
public indirect enum BarKey: Sendable, Hashable {
    case esc, tab, enter, backspace, up, down, left, right, home, end, pageUp, pageDown
    /// Modifiers: sticky (a tap arms one for the next key, a double tap locks it).
    case ctrl, alt, shift
    /// Literal characters, e.g. "/", "|".
    case text(String)
    /// F1–F12.
    case function(Int)
    /// A recorded shortcut.
    case chord(Chord)
    /// App actions: paste the clipboard, attach a file.
    case paste, attach

    /// Ctrl, Alt or Shift.
    public var isModifier: Bool {
        switch self {
        case .ctrl, .alt, .shift: true
        default: false
        }
    }

    /// Repeats while held (`KeyRepeat`): the arrows, Backspace and Tab.
    public var repeats: Bool {
        switch self {
        case .up, .down, .left, .right, .backspace, .tab: true
        default: false
        }
    }

    /// A key a chord can end in: anything that types, not a modifier, an action or another chord.
    public var canEndChord: Bool {
        switch self {
        case .ctrl, .alt, .shift, .paste, .attach, .chord: false
        case .text(let text): text.count == 1
        case .function(let number): KeyEncoding.functionKeys.contains(number)
        default: true
        }
    }

    /// The key's name in a chord's label (`C-Tab`, `M-x`, `S-F5`): never localized, like a key cap.
    var chordName: String {
        switch self {
        case .esc: "Esc"
        case .tab: "Tab"
        case .enter: "Enter"
        case .backspace: "BS"
        case .up: "↑"
        case .down: "↓"
        case .left: "←"
        case .right: "→"
        case .home: "Home"
        case .end: "End"
        case .pageUp: "PgUp"
        case .pageDown: "PgDn"
        case .ctrl: "C"
        case .alt: "M"
        case .shift: "S"
        case .text(" "): "Space"
        case .text(let text): text
        case .function(let number): "F\(number)"
        case .chord(let chord): chord.displayLabel
        case .paste: "Paste"
        case .attach: "Attach"
        }
    }

    /// The simple keys by their name in the saved configuration.
    fileprivate static let named: [String: BarKey] = [
        "esc": .esc, "tab": .tab, "enter": .enter, "backspace": .backspace, "up": .up, "down": .down,
        "left": .left, "right": .right, "home": .home, "end": .end, "pageUp": .pageUp, "pageDown": .pageDown,
        "ctrl": .ctrl, "alt": .alt, "shift": .shift, "paste": .paste, "attach": .attach,
    ]
}

/// A recorded shortcut: modifiers and one key.
public struct Chord: Sendable, Hashable {
    public var ctrl = false
    public var alt = false
    public var shift = false
    /// A non-modifier key, or `.text` of one character (`BarKey.canEndChord`).
    public var key: BarKey
    /// Shown on the key; nil (or empty) shows the generated label ("C-c", "M-x", "S-Tab").
    public var label: String?

    public init(ctrl: Bool = false, alt: Bool = false, shift: Bool = false, key: BarKey, label: String? = nil) {
        self.ctrl = ctrl
        self.alt = alt
        self.shift = shift
        self.key = key
        self.label = label
    }

    /// Emacs style: `C-` ctrl, `M-` alt (meta), `S-` shift, in that order, then the key.
    public var generatedLabel: String {
        (ctrl ? "C-" : "") + (alt ? "M-" : "") + (shift ? "S-" : "") + key.chordName
    }

    /// What the key shows: the recorded label, else the generated one.
    public var displayLabel: String {
        guard let label, !label.trimmingCharacters(in: .whitespaces).isEmpty else { return generatedLabel }
        return label
    }

    /// The chord's modifiers.
    public var modifiers: KeyModifiers {
        var modifiers: KeyModifiers = []
        if ctrl { modifiers.insert(.ctrl) }
        if alt { modifiers.insert(.alt) }
        if shift { modifiers.insert(.shift) }
        return modifiers
    }

    /// Control + one letter, e.g. C-c.
    public static func ctrl(_ letter: String) -> Chord { Chord(ctrl: true, key: .text(letter)) }
}

/// Ctrl, Alt (Option, Meta) and Shift.
public struct KeyModifiers: OptionSet, Sendable, Hashable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let ctrl = KeyModifiers(rawValue: 1 << 0)
    public static let alt = KeyModifiers(rawValue: 1 << 1)
    public static let shift = KeyModifiers(rawValue: 1 << 2)
}

/// A named run of keys: one page of the bar, or one button that pops its keys (`expanded` off).
public struct KeyGroup: Sendable, Hashable, Identifiable {
    /// "common", "chars", "fkeys", "custom", or a UUID for one the user made.
    public var id: String
    /// An English key; the app localizes the built-in ones.
    public var title: String
    public var keys: [BarKey]
    /// Indexes into `keys` of the hidden ones.
    public var hidden: Set<Int> = []
    public var enabled = true
    /// False: shown as one button that pops the keys.
    public var expanded = true

    public init(
        id: String, title: String, keys: [BarKey], hidden: Set<Int> = [], enabled: Bool = true, expanded: Bool = true
    ) {
        self.id = id
        self.title = title
        self.keys = keys
        self.hidden = hidden
        self.enabled = enabled
        self.expanded = expanded
    }

    /// The keys the bar shows, in order.
    public var visibleKeys: [BarKey] {
        keys.enumerated().filter { !hidden.contains($0.offset) }.map(\.element)
    }

    /// Whether the bar shows the group at all: enabled, with a key to show.
    public var shown: Bool { enabled && !visibleKeys.isEmpty }
}

/// The key bar's groups, saved as versioned JSON in the user defaults (`defaultsKey`), and
/// whether the dock shows the mic (hold to talk).
public struct KeyBarConfig: Sendable, Hashable {
    public static let version = 1
    public var version = KeyBarConfig.version
    public var groups: [KeyGroup]
    /// The dock's mic. Saved as `"voice"`; a configuration saved before it existed shows it.
    public var voice: Bool

    public init(groups: [KeyGroup], voice: Bool = true) {
        self.groups = groups
        self.voice = voice
    }

    /// Where the app keeps it.
    public static let defaultsKey = "keybar.v1"
    /// Posted (object nil) after the editor saved a new configuration: the bars reload it.
    public static let changed = Notification.Name("KeyBarConfig.changed")

    /// Common, characters, function keys, and the user's own (off until it has keys).
    public static let `default` = KeyBarConfig(groups: [
        KeyGroup(
            id: "common", title: "Common",
            keys: [
                .esc, .chord(.ctrl("c")), .tab, .left, .down, .up, .right, .ctrl, .alt, .shift, .text("/"), .paste,
                .attach,
            ]),
        KeyGroup(
            id: "chars", title: "Characters",
            keys: ["|", "~", "`", "\\", "{", "}", "[", "]", "<", ">", "$", "&", "*", "#"].map { .text($0) }),
        KeyGroup(id: "fkeys", title: "Function Keys", keys: (1...12).map { .function($0) }),
        KeyGroup(id: "custom", title: "Custom", keys: [], enabled: false),
    ])

    /// The chords under a long press on ctrl, row by row.
    public static let ctrlGrid: [Chord] = ["c", "d", "z", "r", "l", "a", "e", "w", "j"].map { Chord.ctrl($0) }

    /// The saved JSON; nothing saved, anything unreadable, or another version gives the default.
    /// Inside a readable configuration a key the app does not know (an unknown name, F13, a chord
    /// ending in a modifier) is left out, and a group whose ID came before is dropped.
    public static func decode(_ json: String?) -> KeyBarConfig {
        tryDecode(json) ?? .default
    }

    /// As `decode`, but nil when there is JSON that cannot be read (not JSON, no groups, another
    /// version): the editor must not save over it. Nothing saved (nil) is the default.
    public static func tryDecode(_ json: String?) -> KeyBarConfig? {
        guard let json else { return .default }
        guard let data = json.data(using: .utf8),
            let config = try? JSONDecoder().decode(KeyBarConfig.self, from: data),
            config.version == version
        else { return nil }
        return config
    }

    public func encode() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        // Encoding plain values cannot fail.
        guard let data = try? encoder.encode(self) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    public static func load(from defaults: KeyValueBox) -> KeyBarConfig {
        decode(defaults.string(forKey: defaultsKey))
    }

    public func save(to defaults: KeyValueBox) {
        defaults.set(encode(), forKey: Self.defaultsKey)
    }
}

// MARK: - Saved form

// A simple key is its name ("esc"); the others are one-key objects: {"text": "/"}, {"function": 5},
// {"chord": {…}}. A key that is none of these (an unknown name, F13, a chord ending in a modifier)
// fails to decode; its group leaves it out (`LossyKey`). The structure itself (version, groups, a
// group's id, title and keys) has to be there, or the configuration is unreadable.

extension BarKey: Codable {
    private enum CodingKeys: String, CodingKey { case text, function, chord }

    public init(from decoder: Decoder) throws {
        if let single = try? decoder.singleValueContainer(), let name = try? single.decode(String.self) {
            guard let key = BarKey.named[name] else {
                throw DecodingError.dataCorruptedError(in: single, debugDescription: "unknown key \(name)")
            }
            self = key
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let text = try container.decodeIfPresent(String.self, forKey: .text) {
            guard !text.isEmpty else {
                throw DecodingError.dataCorruptedError(forKey: .text, in: container, debugDescription: "empty text")
            }
            self = .text(text)
        } else if let number = try container.decodeIfPresent(Int.self, forKey: .function) {
            guard KeyEncoding.functionKeys.contains(number) else {
                throw DecodingError.dataCorruptedError(forKey: .function, in: container, debugDescription: "no F\(number)")
            }
            self = .function(number)
        } else if let chord = try container.decodeIfPresent(Chord.self, forKey: .chord) {
            self = .chord(chord)
        } else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "unknown key"))
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .text(let text):
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(text, forKey: .text)
        case .function(let number):
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(number, forKey: .function)
        case .chord(let chord):
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(chord, forKey: .chord)
        default:
            var container = encoder.singleValueContainer()
            let name = BarKey.named.first { $0.value == self }?.key ?? ""
            try container.encode(name)
        }
    }
}

extension Chord: Codable {
    private enum CodingKeys: String, CodingKey { case ctrl, alt, shift, key, label }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        key = try container.decode(BarKey.self, forKey: .key)
        guard key.canEndChord else {
            throw DecodingError.dataCorruptedError(forKey: .key, in: container, debugDescription: "not a chord's key")
        }
        ctrl = try container.decodeIfPresent(Bool.self, forKey: .ctrl) ?? false
        alt = try container.decodeIfPresent(Bool.self, forKey: .alt) ?? false
        shift = try container.decodeIfPresent(Bool.self, forKey: .shift) ?? false
        label = try container.decodeIfPresent(String.self, forKey: .label)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(key, forKey: .key)
        if ctrl { try container.encode(true, forKey: .ctrl) }
        if alt { try container.encode(true, forKey: .alt) }
        if shift { try container.encode(true, forKey: .shift) }
        try container.encodeIfPresent(label, forKey: .label)
    }
}

/// One saved key, nil when it cannot be read.
private struct LossyKey: Decodable {
    let key: BarKey?
    init(from decoder: Decoder) throws {
        key = try? BarKey(from: decoder)
    }
}

extension KeyGroup: Codable {
    private enum CodingKeys: String, CodingKey { case id, title, keys, hidden, enabled, expanded }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        // Keys this version cannot read are left out; the hidden indexes move with the rest, and
        // ones that pointed past the keys or at a dropped key go.
        let saved = try container.decode([LossyKey].self, forKey: .keys)
        let savedHidden = Set(try container.decodeIfPresent([Int].self, forKey: .hidden) ?? [])
        var keys: [BarKey] = []
        var hidden: Set<Int> = []
        for (index, entry) in saved.enumerated() {
            guard let key = entry.key else { continue }
            if savedHidden.contains(index) { hidden.insert(keys.count) }
            keys.append(key)
        }
        self.keys = keys
        self.hidden = hidden
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        expanded = try container.decodeIfPresent(Bool.self, forKey: .expanded) ?? true
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(title, forKey: .title)
        try container.encode(keys, forKey: .keys)
        try container.encode(hidden.sorted(), forKey: .hidden)
        try container.encode(enabled, forKey: .enabled)
        try container.encode(expanded, forKey: .expanded)
    }
}

extension KeyBarConfig: Codable {
    private enum CodingKeys: String, CodingKey { case version, groups, voice }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        // A repeated ID: the first group keeps it.
        var seen: Set<String> = []
        groups = try container.decode([KeyGroup].self, forKey: .groups).filter { seen.insert($0.id).inserted }
        // Added after version 1 shipped, without a version change: missing means shown.
        voice = try container.decodeIfPresent(Bool.self, forKey: .voice) ?? true
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(version, forKey: .version)
        try container.encode(groups, forKey: .groups)
        try container.encode(voice, forKey: .voice)
    }
}

// MARK: - Bytes

/// The bytes a key sends, xterm style. The terminal sends the bar's keys through libghostty's key
/// encoder, which also follows the program's modes (application cursor keys, the kitty keyboard
/// protocol); this is the plain encoding for wherever that encoder is not there.
public enum KeyEncoding {
    /// The function keys the bar has.
    public static let functionKeys = 1...12

    /// The bytes a key sends with the given modifiers (xterm conventions):
    /// esc "\u{1B}", tab "\t" (shift: "\u{1B}[Z", with ctrl or alt too "\u{1B}[1;<m>Z"), enter "\r",
    /// backspace "\u{7F}" (ctrl: 0x08),
    /// arrows "\u{1B}[A".."D" or with modifiers "\u{1B}[1;<m>A" where m = 1 + shift + 2·alt + 4·ctrl,
    /// home/end "\u{1B}[H"/"\u{1B}[F", pageUp/Down "\u{1B}[5~"/"\u{1B}[6~", F1–F4 "\u{1B}OP".."OS",
    /// F5–F12 "\u{1B}[15~","[17~","[18~","[19~","[20~","[21~","[23~","[24~" (modifiers as ;m),
    /// ctrl + letter → letter & 0x1F (also @[\]^_; space and 2 → 0, / → 0x1F, 6 → 0x1E, ? and 8 →
    /// 0x7F, as xterm), alt + x → "\u{1B}" + x,
    /// shift + letter → uppercase. Nil for a key that sends nothing (a modifier, an action).
    public static func bytes(for key: BarKey, ctrl: Bool, alt: Bool, shift: Bool) -> [UInt8]? {
        let esc: UInt8 = 0x1B
        let meta: [UInt8] = alt ? [esc] : []
        let parameter = 1 + (shift ? 1 : 0) + (alt ? 2 : 0) + (ctrl ? 4 : 0)
        /// `ESC [ <final>`, or `ESC [ 1 ; m <final>` with modifiers.
        func cursor(_ final: Character) -> [UInt8] {
            let body = parameter == 1 ? "\(final)" : "1;\(parameter)\(final)"
            return [esc] + Array(("[" + body).utf8)
        }
        /// `ESC [ n ~`, or `ESC [ n ; m ~` with modifiers.
        func tilde(_ number: Int) -> [UInt8] {
            let body = parameter == 1 ? "\(number)~" : "\(number);\(parameter)~"
            return [esc] + Array(("[" + body).utf8)
        }
        switch key {
        case .esc: return meta + [esc]
        case .tab:
            // Back-tab; with Ctrl or Alt as well, xterm's `CSI 1 ; m Z`.
            guard shift else { return meta + [0x09] }
            return ctrl || alt ? cursor("Z") : [esc] + Array("[Z".utf8)
        case .enter: return meta + [0x0D]
        case .backspace: return meta + [ctrl ? 0x08 : 0x7F]
        case .up: return cursor("A")
        case .down: return cursor("B")
        case .right: return cursor("C")
        case .left: return cursor("D")
        case .home: return cursor("H")
        case .end: return cursor("F")
        case .pageUp: return tilde(5)
        case .pageDown: return tilde(6)
        case .function(let number):
            guard functionKeys.contains(number) else { return nil }
            if number <= 4 {
                let final = Character(UnicodeScalar(UInt8(ascii: "P") + UInt8(number - 1)))
                return parameter == 1 ? [esc] + Array("O\(final)".utf8) : cursor(final)
            }
            let codes = [5: 15, 6: 17, 7: 18, 8: 19, 9: 20, 10: 21, 11: 23, 12: 24]
            return codes[number].map(tilde)
        case .text(let text):
            guard !text.isEmpty else { return nil }
            var out = meta
            for character in text {
                let typed = shift && character.isLetter ? Character(character.uppercased()) : character
                if ctrl, let control = controlByte(typed) {
                    out.append(control)
                } else {
                    out += Array(String(typed).utf8)
                }
            }
            return out
        case .chord(let chord):
            return bytes(for: chord.key, ctrl: ctrl || chord.ctrl, alt: alt || chord.alt, shift: shift || chord.shift)
        case .ctrl, .alt, .shift, .paste, .attach:
            return nil
        }
    }

    /// Ctrl + a character, as xterm: a letter, `@ [ \ ] ^ _` → its code & 0x1F, space and `2` → 0,
    /// `/` → 0x1F, `6` → 0x1E, `?` and `8` → DEL. Nil for a character Ctrl does not change.
    static func controlByte(_ character: Character) -> UInt8? {
        guard let ascii = character.asciiValue else { return nil }
        switch ascii {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "@"),
            UInt8(ascii: "["), UInt8(ascii: "\\"), UInt8(ascii: "]"), UInt8(ascii: "^"), UInt8(ascii: "_"):
            return ascii & 0x1F
        case UInt8(ascii: " "), UInt8(ascii: "2"):
            return 0
        case UInt8(ascii: "/"):
            return 0x1F
        case UInt8(ascii: "6"):
            return 0x1E
        case UInt8(ascii: "?"), UInt8(ascii: "8"):
            return 0x7F
        default:
            return nil
        }
    }
}

// MARK: - Timing

/// One sticky modifier on the bar: a tap arms it for the next key; a second tap within
/// `lockWindow` locks it until it is tapped again; a later tap on an armed one releases it.
public struct StickyModifier: Sendable, Hashable {
    public enum Activation: Sendable, Hashable { case off, armed, locked }

    public static let lockWindow: TimeInterval = 0.3

    public private(set) var activation: Activation = .off
    private var lastTap: Date = .distantPast

    public init() {}

    public var isActive: Bool { activation != .off }

    public mutating func tap(at now: Date) {
        switch activation {
        case .off: activation = .armed
        case .armed: activation = now.timeIntervalSince(lastTap) < Self.lockWindow ? .locked : .off
        case .locked: activation = .off
        }
        lastTap = now
    }

    /// A key goes out: true if it takes this modifier. An armed one is spent; a locked one stays.
    public mutating func consume() -> Bool {
        switch activation {
        case .off: return false
        case .armed:
            activation = .off
            return true
        case .locked: return true
        }
    }

    public mutating func reset() {
        activation = .off
    }
}

/// Held keys repeat (`BarKey.repeats`): after `delay`, every `interval` (about 15 a second).
public enum KeyRepeat {
    public static let delay: TimeInterval = 0.4
    public static let interval: TimeInterval = 0.066
}

/// The joystick: dragging past `deadZone` from where the finger came down sends the arrow of the
/// dominant axis, again every `interval(distance:)`, faster the farther the finger is.
public enum Joystick {
    /// Points from the start before anything is sent (a tap sends nothing).
    public static let deadZone = 12.0
    /// Points from the start where the repeat is fastest.
    public static let fullSpeed = 60.0
    /// The repeat interval just past the dead zone, and at full speed.
    public static let slowest: TimeInterval = 0.2
    public static let fastest: TimeInterval = 0.04
    /// The other axis has to lead by this much to change the direction (no flicker on a diagonal).
    public static let switchRatio = 1.25

    /// The arrow for a drag of (dx, dy) points (y grows downwards), nil inside the dead zone.
    /// `current` is the arrow being sent, kept until the other axis clearly leads.
    public static func direction(dx: Double, dy: Double, current: BarKey?) -> BarKey? {
        guard (dx * dx + dy * dy).squareRoot() > deadZone else { return nil }
        let horizontal: BarKey = dx < 0 ? .left : .right
        let vertical: BarKey = dy < 0 ? .up : .down
        switch current {
        case .left?, .right?:
            return abs(dy) > abs(dx) * switchRatio ? vertical : horizontal
        case .up?, .down?:
            return abs(dx) > abs(dy) * switchRatio ? horizontal : vertical
        default:
            return abs(dx) >= abs(dy) ? horizontal : vertical
        }
    }

    /// The repeat interval at `distance` points from the start: `slowest` just past the dead
    /// zone, down to `fastest` at `fullSpeed` and beyond; nil inside the dead zone.
    public static func interval(distance: Double) -> TimeInterval? {
        guard distance > deadZone else { return nil }
        guard distance < fullSpeed else { return fastest }
        let t = (distance - deadZone) / (fullSpeed - deadZone)
        return slowest - t * (slowest - fastest)
    }
}
