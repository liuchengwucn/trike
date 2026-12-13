import Foundation
import Testing

@testable import TrikeSession

// MARK: configuration

@Test func defaultHasFourGroupsInOrder() {
    let groups = KeyBarConfig.default.groups
    #expect(groups.map(\.id) == ["common", "chars", "fkeys", "custom"])
    #expect(groups[0].keys.first == .esc)
    #expect(groups[0].keys[1] == .chord(.ctrl("c")))
    #expect(groups[0].keys.contains(.paste) && groups[0].keys.contains(.attach))
    #expect(groups[1].keys.count == 14)
    #expect(groups[2].keys == (1...12).map { BarKey.function($0) })
    // The user's own group is off until it has keys, and not shown either way while empty.
    #expect(!groups[3].enabled)
    #expect(!groups[3].shown)
    let builtInShown = groups.prefix(3).allSatisfy { $0.shown }
    #expect(builtInShown)
}

@Test func configRoundTrips() {
    var config = KeyBarConfig.default
    config.groups[0].hidden = [2, 5]
    config.groups[2].expanded = false
    config.groups[3].keys = [
        .chord(Chord(ctrl: true, shift: true, key: .tab)),
        .chord(Chord(alt: true, key: .text("x"), label: "Meta X")),
        .chord(Chord(ctrl: true, key: .function(5))),
        .text("git status"),
        .home, .pageDown,
    ]
    config.groups[3].enabled = true
    let json = config.encode()
    #expect(KeyBarConfig.decode(json) == config)
    // Encoding is stable (sorted keys, sorted hidden indexes).
    #expect(KeyBarConfig.decode(json).encode() == json)
    #expect(KeyBarConfig.decode(KeyBarConfig.default.encode()) == .default)
}

@Test func unreadableOrOtherVersionDecodesToDefault() {
    var future = KeyBarConfig.default
    future.version = 2
    let missingGroups = #"{"version":1}"#
    let groupWithoutID = #"{"version":1,"groups":[{"title":"A","keys":[]}]}"#
    for json in [future.encode(), "", "{", "[]", missingGroups, groupWithoutID] {
        #expect(KeyBarConfig.decode(json) == .default)
        // The editor must not save over what it could not read.
        #expect(KeyBarConfig.tryDecode(json) == nil)
    }
    // Nothing saved yet: the default, which the editor may save.
    #expect(KeyBarConfig.decode(nil) == .default)
    #expect(KeyBarConfig.tryDecode(nil) == .default)
    #expect(KeyBarConfig.tryDecode(KeyBarConfig.default.encode()) == .default)
}

@Test func unreadableKeysAreLeftOutAndHiddenIndexesFollow() throws {
    // An unknown name, F13 and a chord ending in a modifier go; the hidden "|" (index 3) and "/"
    // (index 5) move to their new places; index 1 pointed at a dropped key, 9 past the end.
    let json = #"""
        {"version":1,"groups":[{"id":"a","title":"A","hidden":[1,3,5,9],"keys":[
          "esc","hyper",{"function":13},{"text":"|"},{"chord":{"ctrl":true,"key":"alt"}},{"text":"/"},
          {"chord":{"ctrl":true,"key":{"text":"c"}}},{"function":12},{"text":""}]}]}
        """#
    let config = try #require(KeyBarConfig.tryDecode(json))
    let group = try #require(config.groups.first)
    #expect(group.keys == [.esc, .text("|"), .text("/"), .chord(.ctrl("c")), .function(12)])
    #expect(group.hidden == [1, 2])
    #expect(group.visibleKeys == [.esc, .chord(.ctrl("c")), .function(12)])
}

@Test func repeatedGroupIDsKeepTheFirst() throws {
    let json = #"""
        {"version":1,"groups":[{"id":"a","title":"First","keys":["esc"]},
          {"id":"b","title":"B","keys":["tab"]},{"id":"a","title":"Second","keys":["enter"]}]}
        """#
    let config = try #require(KeyBarConfig.tryDecode(json))
    #expect(config.groups.map(\.id) == ["a", "b"])
    #expect(config.groups[0].title == "First")
}

@Test func missingOptionalFieldsTakeDefaults() {
    let json = #"{"version":1,"groups":[{"id":"a","title":"A","keys":["esc",{"text":"/"}],"hidden":[1,9]}]}"#
    let config = KeyBarConfig.decode(json)
    #expect(config.groups.count == 1)
    let group = config.groups[0]
    #expect(group.enabled && group.expanded)
    // An index past the keys is dropped.
    #expect(group.hidden == [1])
    #expect(group.visibleKeys == [.esc])
}

@Test func voiceIsShownByDefaultAndInOlderConfigurations() throws {
    #expect(KeyBarConfig.default.voice)
    // Saved before the mic existed (no "voice"): still readable, groups intact, the mic shown.
    let older = #"""
        {"groups":[{"enabled":true,"expanded":false,"hidden":[1],"id":"common","keys":["esc","tab"],"title":"Common"}],"version":1}
        """#
    let config = try #require(KeyBarConfig.tryDecode(older))
    #expect(config.voice)
    #expect(config.groups.map(\.id) == ["common"])
    #expect(config.groups[0].visibleKeys == [.esc])
    #expect(!config.groups[0].expanded)
    // Hidden, it stays hidden through a save; and the default's own JSON round-trips.
    var hidden = config
    hidden.voice = false
    #expect(KeyBarConfig.decode(hidden.encode()) == hidden)
    #expect(hidden.encode().contains(#""voice":false"#))
    #expect(KeyBarConfig.decode(KeyBarConfig.default.encode()).voice)
}

@Test func configLoadsAndSavesThroughDefaults() {
    final class Box: KeyValueBox {
        var values: [String: Any] = [:]
        func string(forKey key: String) -> String? { values[key] as? String }
        func set(_ value: Any?, forKey key: String) { values[key] = value }
    }
    let box = Box()
    #expect(KeyBarConfig.load(from: box) == .default)
    var config = KeyBarConfig.default
    config.groups[1].enabled = false
    config.save(to: box)
    #expect(box.values["keybar.v1"] != nil)
    #expect(KeyBarConfig.load(from: box) == config)
}

// MARK: encoding

private func bytes(_ key: BarKey, ctrl: Bool = false, alt: Bool = false, shift: Bool = false) -> [UInt8]? {
    KeyEncoding.bytes(for: key, ctrl: ctrl, alt: alt, shift: shift)
}

private func ascii(_ text: String) -> [UInt8] { Array(text.utf8) }

@Test func keyEncodingVectors() {
    #expect(bytes(.chord(.ctrl("c"))) == [0x03])
    #expect(bytes(.text("c"), ctrl: true) == [0x03])
    #expect(bytes(.text("x"), alt: true) == [0x1B, 0x78])
    #expect(bytes(.tab, shift: true) == [0x1B] + ascii("[Z"))
    #expect(bytes(.up, ctrl: true) == [0x1B] + ascii("[1;5A"))
    #expect(bytes(.function(5)) == [0x1B] + ascii("[15~"))
    #expect(bytes(.function(1)) == [0x1B] + ascii("OP"))
    #expect(bytes(.text(" "), ctrl: true) == [0x00])
    #expect(bytes(.backspace) == [0x7F])
}

@Test func keyEncodingPlainKeys() {
    #expect(bytes(.esc) == [0x1B])
    #expect(bytes(.tab) == [0x09])
    #expect(bytes(.enter) == [0x0D])
    #expect(bytes(.up) == [0x1B] + ascii("[A"))
    #expect(bytes(.down) == [0x1B] + ascii("[B"))
    #expect(bytes(.right) == [0x1B] + ascii("[C"))
    #expect(bytes(.left) == [0x1B] + ascii("[D"))
    #expect(bytes(.home) == [0x1B] + ascii("[H"))
    #expect(bytes(.end) == [0x1B] + ascii("[F"))
    #expect(bytes(.pageUp) == [0x1B] + ascii("[5~"))
    #expect(bytes(.pageDown) == [0x1B] + ascii("[6~"))
    #expect(bytes(.function(4)) == [0x1B] + ascii("OS"))
    #expect(bytes(.function(12)) == [0x1B] + ascii("[24~"))
    #expect(bytes(.text("/")) == ascii("/"))
    #expect(bytes(.text("é")) == ascii("é"))
}

@Test func keyEncodingModifiers() {
    // m = 1 + shift + 2·alt + 4·ctrl
    #expect(bytes(.left, shift: true) == [0x1B] + ascii("[1;2D"))
    #expect(bytes(.right, alt: true) == [0x1B] + ascii("[1;3C"))
    #expect(bytes(.down, ctrl: true, alt: true, shift: true) == [0x1B] + ascii("[1;8B"))
    #expect(bytes(.pageUp, ctrl: true) == [0x1B] + ascii("[5;5~"))
    #expect(bytes(.function(2), shift: true) == [0x1B] + ascii("[1;2Q"))
    #expect(bytes(.function(5), ctrl: true) == [0x1B] + ascii("[15;5~"))
    #expect(bytes(.text("a"), shift: true) == ascii("A"))
    #expect(bytes(.text("a"), ctrl: true, alt: true) == [0x1B, 0x01])
    #expect(bytes(.text("["), ctrl: true) == [0x1B])
    #expect(bytes(.text("@"), ctrl: true) == [0x00])
    #expect(bytes(.text("1"), ctrl: true) == ascii("1"))
    // xterm's Ctrl on / 2 6 8.
    #expect(bytes(.text("/"), ctrl: true) == [0x1F])
    #expect(bytes(.text("2"), ctrl: true) == [0x00])
    #expect(bytes(.text("6"), ctrl: true) == [0x1E])
    #expect(bytes(.text("8"), ctrl: true) == [0x7F])
    #expect(bytes(.text("?"), ctrl: true) == [0x7F])
    // Back-tab keeps Ctrl and Alt as a parameter; plain Tab ignores Ctrl.
    #expect(bytes(.tab, ctrl: true, shift: true) == [0x1B] + ascii("[1;6Z"))
    #expect(bytes(.tab, alt: true, shift: true) == [0x1B] + ascii("[1;4Z"))
    #expect(bytes(.tab, ctrl: true) == [0x09])
    #expect(bytes(.tab, alt: true) == [0x1B, 0x09])
    #expect(bytes(.esc, alt: true) == [0x1B, 0x1B])
    #expect(bytes(.enter, alt: true) == [0x1B, 0x0D])
    #expect(bytes(.backspace, ctrl: true) == [0x08])
    // A chord's own modifiers join the sticky ones.
    #expect(bytes(.chord(Chord(ctrl: true, shift: true, key: .tab))) == [0x1B] + ascii("[1;6Z"))
    #expect(bytes(.chord(.ctrl("c")), alt: true) == [0x1B, 0x03])
}

@Test func keysThatSendNothing() {
    for key: BarKey in [.ctrl, .alt, .shift, .paste, .attach, .function(13), .function(0), .text("")] {
        #expect(bytes(key) == nil)
    }
}

@Test func generatedChordLabels() {
    #expect(Chord.ctrl("c").displayLabel == "C-c")
    #expect(Chord(alt: true, key: .text("x")).displayLabel == "M-x")
    #expect(Chord(ctrl: true, shift: true, key: .tab).displayLabel == "C-S-Tab")
    #expect(Chord(ctrl: true, alt: true, key: .up).displayLabel == "C-M-↑")
    #expect(Chord(shift: true, key: .function(5)).displayLabel == "S-F5")
    #expect(Chord(ctrl: true, key: .text(" ")).displayLabel == "C-Space")
    // A recorded label wins; a blank one does not.
    #expect(Chord(ctrl: true, key: .text("c"), label: "Stop").displayLabel == "Stop")
    #expect(Chord(ctrl: true, key: .text("c"), label: "  ").displayLabel == "C-c")
}

@Test func ctrlGridIsThreeByThree() {
    #expect(KeyBarConfig.ctrlGrid.map(\.displayLabel) == ["C-c", "C-d", "C-z", "C-r", "C-l", "C-a", "C-e", "C-w", "C-j"])
}

// MARK: timing

@Test func stickyModifierArmsLocksAndReleases() {
    let start = Date(timeIntervalSince1970: 1000)
    var modifier = StickyModifier()
    modifier.tap(at: start)
    #expect(modifier.activation == .armed)
    // Armed: the next key takes it once.
    let first = modifier.consume()
    #expect(first)
    #expect(modifier.activation == .off)
    let second = modifier.consume()
    #expect(!second)

    // A double tap locks it for every key, until tapped again.
    modifier.tap(at: start)
    modifier.tap(at: start.addingTimeInterval(0.2))
    #expect(modifier.activation == .locked)
    let held = [modifier.consume(), modifier.consume()]
    #expect(held == [true, true])
    #expect(modifier.activation == .locked)
    modifier.tap(at: start.addingTimeInterval(5))
    #expect(modifier.activation == .off)

    // A slow second tap releases it.
    modifier.tap(at: start.addingTimeInterval(10))
    modifier.tap(at: start.addingTimeInterval(10.5))
    #expect(modifier.activation == .off)
}

@Test func joystickDirectionAndSpeed() {
    #expect(Joystick.direction(dx: 8, dy: 8, current: nil) == nil)
    #expect(Joystick.direction(dx: 20, dy: 5, current: nil) == .right)
    #expect(Joystick.direction(dx: -20, dy: 5, current: nil) == .left)
    #expect(Joystick.direction(dx: 3, dy: -20, current: nil) == .up)
    #expect(Joystick.direction(dx: 3, dy: 20, current: nil) == .down)
    // Near the diagonal the current direction holds until the other axis clearly leads.
    #expect(Joystick.direction(dx: 20, dy: 22, current: .right) == .right)
    #expect(Joystick.direction(dx: 20, dy: 30, current: .right) == .down)
    #expect(Joystick.interval(distance: 10) == nil)
    #expect(abs(Joystick.interval(distance: 12.001)! - 0.2) < 0.001)
    #expect(abs(Joystick.interval(distance: 36)! - 0.12) < 0.001)
    #expect(Joystick.interval(distance: 60) == 0.04)
    #expect(Joystick.interval(distance: 200) == 0.04)
}

@Test func repeatingKeys() {
    let repeating = [BarKey.up, .down, .left, .right, .backspace, .tab].filter { $0.repeats }
    let once = [BarKey.esc, .enter, .ctrl, .text("/"), .paste].filter { $0.repeats }
    #expect(repeating.count == 6)
    #expect(once.isEmpty)
}
