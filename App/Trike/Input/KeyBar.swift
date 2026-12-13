import TrikeSession
import UIKit

/// What the key bar drives: the terminal view whose accessory it is (`TrikeTerminalView`, which
/// owns the sticky modifiers and talks to libghostty).
@MainActor
protocol KeyBarHost: AnyObject {
    /// Sends a key. `held` nil: a new press, which takes the sticky modifiers (an armed one is
    /// spent) and returns the ones it took; a repeat of that press passes them back.
    @discardableResult func keyBarSend(_ key: BarKey, held: KeyModifiers?) -> KeyModifiers
    /// Ctrl, Alt or Shift: off, armed for the next key, or locked.
    func keyBarActivation(_ modifier: BarKey) -> StickyModifier.Activation
    func keyBarToggle(_ modifier: BarKey)
    /// The page has an attach action: the attach key shows only then.
    var keyBarCanAttach: Bool { get }
    func keyBarPaste()
    func keyBarAttach()
    func keyBarCompose()
    func keyBarHideKeyboard()
}

/// The terminal's own key bar above the software keyboard: ✎ (the compose box), the
/// configured groups as a strip of keys that pages group by group with page dots underneath, the
/// joystick, and keyboard-hide. Modifiers are sticky (tap: the next key, double tap: locked); a
/// long press on ctrl raises a 3 × 3 grid of chords; the arrows, Backspace and Tab repeat while
/// held. The keys come from `KeyBarConfig` (user defaults `keybar.v1`), reloaded when
/// `KeyBarConfig.changed` is posted.
///
/// It looks like the page's other floating controls (the dock it stands in for): three floating
/// pills on the terminal's paper, a circle for ✎, the strip's pill, and one for the joystick and
/// keyboard-hide. Keys are glyphs on the pill; a plate shows under a key only while it is pressed
/// (`keyDown`), armed (`keyOn`) or locked (`accent`). The bar itself is transparent, so it reads
/// the same over iOS 18's keyboard band and iOS 26's floating keyboard.
final class KeyBar: UIView, UIInputViewAudioFeedback, UIScrollViewDelegate {
    weak var host: KeyBarHost?

    /// The pane's program works or waits for the user: C-c turns red.
    var interruptible = false {
        didSet { if interruptible != oldValue { refreshKeys() } }
    }

    static let height = Tokens.Size.key + Tokens.Space.m
    /// How long ctrl is held before the chord grid comes up.
    static let gridPress: TimeInterval = 0.35

    private var config: KeyBarConfig
    private let composePill = FloatingPill()
    private let stripPill = FloatingPill()
    private let endPill = FloatingPill()
    private let composeButton = UIButton(type: .system)
    private let hideButton = UIButton(type: .system)
    private let joystick = JoystickControl()
    /// Clips and fades the strip at its ends.
    private let stripClip = UIView()
    private let fade = CAGradientLayer()
    private let strip = KeyStrip()
    private let dots = PageDots()
    /// One per shown group: its buttons (the keys, or the one button of a collapsed group).
    private var segments: [Segment] = []
    /// Content offsets the strip comes to rest at: each group's start, and the pages of a long one.
    private var stops: [CGFloat] = []
    private let haptics = UIImpactFeedbackGenerator(style: .light)

    private struct Segment {
        let group: KeyGroup
        let buttons: [KeyButton]
        var start: CGFloat = 0
        var end: CGFloat = 0
    }

    init(host: KeyBarHost) {
        self.host = host
        config = Self.loadConfig()
        super.init(frame: CGRect(x: 0, y: 0, width: 0, height: Self.height))
        autoresizingMask = .flexibleWidth
        backgroundColor = .clear
        // The pills are backdrops only; the controls lie over them, with hit targets taller than
        // the pills.
        for pill in [composePill, stripPill, endPill] { addSubview(pill) }
        // The chord grid and the joystick's pad rise above the bar.
        clipsToBounds = false
        accessibilityLabel = String(localized: "Key Bar")

        configureEndButton(
            composeButton, symbol: "square.and.pencil", label: String(localized: "Compose"),
            action: { $0.host?.keyBarCompose() })
        configureEndButton(
            hideButton, symbol: "keyboard.chevron.compact.down", label: String(localized: "Hide Keyboard"),
            action: { $0.host?.keyBarHideKeyboard() })
        addSubview(composeButton)
        addSubview(hideButton)

        joystick.onBegin = { [weak self] in self?.joystickBegan() }
        joystick.onMove = { [weak self] offset in self?.joystickMoved(offset) }
        joystick.onEnd = { [weak self] in self?.joystickEnded() }
        joystick.onAccessibilityArrow = { [weak self] key in self?.host?.keyBarSend(key, held: nil) }
        addSubview(joystick)

        strip.delegate = self
        strip.showsHorizontalScrollIndicator = false
        strip.showsVerticalScrollIndicator = false
        strip.alwaysBounceHorizontal = false
        strip.decelerationRate = .fast
        strip.delaysContentTouches = false
        strip.scrollsToTop = false
        strip.clipsToBounds = false
        stripClip.clipsToBounds = true
        stripClip.addSubview(strip)
        fade.startPoint = CGPoint(x: 0, y: 0.5)
        fade.endPoint = CGPoint(x: 1, y: 0.5)
        stripClip.layer.mask = fade
        addSubview(stripClip)
        dots.isAccessibilityElement = false
        dots.accessibilityElementsHidden = true
        addSubview(dots)

        NotificationCenter.default.addObserver(
            self, selector: #selector(configChanged), name: KeyBarConfig.changed, object: nil)
        rebuild()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: Self.height)
    }

    /// Key taps click like the system keyboard's keys (when the user has keyboard clicks on).
    var enableInputClicksWhenVisible: Bool { true }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // The keyboard went away under a finger: nothing may keep repeating.
        if window == nil { cancelInteractions() }
        #if DEBUG
            if window != nil { applyDebugState() }
        #endif
    }

    // MARK: configuration

    private static func loadConfig() -> KeyBarConfig {
        var config = KeyBarConfig.load(from: UserDefaults.standard)
        #if DEBUG
            if DebugLaunch.current.keyBar.contains("collapsed"), let index = config.groups.firstIndex(where: { $0.id == "fkeys" }) {
                config.groups[index].expanded = false
            }
        #endif
        return config
    }

    @objc nonisolated private func configChanged() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            config = Self.loadConfig()
            rebuild()
        }
    }

    /// Builds the strip's keys again: the configuration, or whether attach is there, changed.
    func rebuild() {
        // The buttons a repeat or the grid hold are about to go.
        stopRepeat()
        closeGrid()
        closePopover()
        for segment in segments { segment.buttons.forEach { $0.removeFromSuperview() } }
        let canAttach = host?.keyBarCanAttach ?? false
        segments = config.groups.filter(\.shown).compactMap { group in
            let buttons: [KeyButton]
            if group.expanded {
                buttons = group.visibleKeys.filter { $0 != .attach || canAttach }.map(makeKey)
            } else {
                buttons = [makeGroupButton(group)]
            }
            return buttons.isEmpty ? nil : Segment(group: group, buttons: buttons)
        }
        for segment in segments { segment.buttons.forEach(strip.addSubview) }
        dots.count = segments.count
        strip.contentOffset = .zero
        refreshKeys()
        setNeedsLayout()
    }

    // MARK: keys

    private func makeKey(_ key: BarKey) -> KeyButton {
        let button = KeyButton(key: key)
        if key.isModifier {
            button.addAction(UIAction { [weak self] _ in self?.toggle(key) }, for: .touchUpInside)
            if key == .ctrl {
                let press = UILongPressGestureRecognizer(target: self, action: #selector(ctrlPress(_:)))
                press.minimumPressDuration = Self.gridPress
                button.addGestureRecognizer(press)
                // VoiceOver cannot slide over the grid: its chords are the key's actions.
                button.accessibilityCustomActions = KeyBarConfig.ctrlGrid.map { chord in
                    UIAccessibilityCustomAction(name: KeyButton.spoken(chord)) { [weak self] _ in
                        self?.host?.keyBarSend(.chord(chord), held: nil)
                        return true
                    }
                }
            }
        } else if key.repeats {
            button.addAction(UIAction { [weak self, weak button] _ in button.map { self?.beginRepeat($0) } }, for: .touchDown)
            button.addAction(UIAction { [weak self] _ in self?.endRepeat(sendIfShort: true) }, for: .touchUpInside)
            for event: UIControl.Event in [.touchUpOutside, .touchCancel] {
                button.addAction(UIAction { [weak self] _ in self?.endRepeat(sendIfShort: false) }, for: event)
            }
        } else {
            button.addAction(UIAction { [weak self] _ in self?.press(key) }, for: .touchUpInside)
        }
        return button
    }

    /// A collapsed group: one button that pops its keys over the strip.
    private func makeGroupButton(_ group: KeyGroup) -> KeyButton {
        let button = KeyButton(groupTitle: Self.title(of: group))
        button.addAction(UIAction { [weak self] _ in self?.openPopover(group) }, for: .touchUpInside)
        return button
    }

    /// A built-in group's title in the user's language; the user's own as typed.
    static func title(of group: KeyGroup) -> String {
        switch group.id {
        case "common": String(localized: "Common")
        case "chars": String(localized: "Characters")
        case "fkeys": String(localized: "Function Keys")
        case "custom": String(localized: "Custom")
        default: group.title
        }
    }

    /// A key that sends (not a modifier, not a held repeat).
    private func press(_ key: BarKey) {
        switch key {
        case .paste: host?.keyBarPaste()
        case .attach: host?.keyBarAttach()
        default: host?.keyBarSend(key, held: nil)
        }
        UIDevice.current.playInputClick()
        closePopover()
    }

    private func toggle(_ modifier: BarKey) {
        host?.keyBarToggle(modifier)
        UIDevice.current.playInputClick()
        refreshKeys()
    }

    /// The modifiers' states and C-c's tint, as the host has them now.
    func refreshKeys() {
        for button in allButtons {
            guard let key = button.key else { continue }
            if key.isModifier {
                button.activation = host?.keyBarActivation(key) ?? .off
            }
            button.alarming = interruptible && Self.isInterrupt(key)
        }
    }

    private var allButtons: [KeyButton] {
        segments.flatMap(\.buttons) + (popover?.buttons ?? [])
    }

    private static func isInterrupt(_ key: BarKey) -> Bool {
        guard case .chord(let chord) = key else { return false }
        return chord.ctrl && !chord.alt && !chord.shift && chord.key == .text("c")
    }

    // MARK: repeat

    private var repeatTimer: Timer?
    private var repeating: (button: KeyButton, held: KeyModifiers?)?

    /// Held: the first press after `KeyRepeat.delay`, then one every `KeyRepeat.interval`. A tap
    /// sends on lift instead (`endRepeat`), so a swipe across the strip that starts on an arrow
    /// sends nothing.
    private func beginRepeat(_ button: KeyButton) {
        stopRepeat()
        repeating = (button, nil)
        schedule(after: KeyRepeat.delay)
    }

    private func schedule(after interval: TimeInterval) {
        let timer = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.repeatFired() }
        }
        RunLoop.main.add(timer, forMode: .common)
        repeatTimer = timer
    }

    private func repeatFired() {
        guard let (button, held) = repeating, let key = button.key, let host else { return }
        if held == nil {
            // From here on the finger stays on the key: the strip must not scroll away under it.
            strip.panGestureRecognizer.isEnabled = false
        }
        repeating = (button, host.keyBarSend(key, held: held))
        UIDevice.current.playInputClick()
        schedule(after: KeyRepeat.interval)
    }

    private func endRepeat(sendIfShort: Bool) {
        if sendIfShort, let (button, held) = repeating, held == nil, let key = button.key {
            host?.keyBarSend(key, held: nil)
            UIDevice.current.playInputClick()
            closePopover()
        }
        stopRepeat()
    }

    private func stopRepeat() {
        repeatTimer?.invalidate()
        repeatTimer = nil
        repeating = nil
        strip.panGestureRecognizer.isEnabled = true
    }

    // MARK: ctrl grid

    private var grid: ChordGrid?

    @objc private func ctrlPress(_ press: UILongPressGestureRecognizer) {
        guard let button = press.view as? KeyButton else { return }
        switch press.state {
        case .began:
            let grid = ChordGrid(chords: KeyBarConfig.ctrlGrid)
            addSubview(grid)
            grid.frame = gridFrame(above: button, size: grid.intrinsicContentSize)
            self.grid = grid
            strip.panGestureRecognizer.isEnabled = false
            haptics.prepare()
            haptics.impactOccurred()
        case .changed:
            guard let grid else { return }
            let index = grid.index(at: press.location(in: grid))
            if index != grid.highlighted {
                grid.highlighted = index
                if index != nil { haptics.impactOccurred() }
            }
        case .ended:
            if let grid, let index = grid.index(at: press.location(in: grid)) {
                host?.keyBarSend(.chord(grid.chords[index]), held: nil)
                UIDevice.current.playInputClick()
            }
            closeGrid()
        default:
            closeGrid()
        }
    }

    /// Above the key, centred on it, kept inside the bar's width.
    private func gridFrame(above button: KeyButton, size: CGSize) -> CGRect {
        let plate = button.convert(button.plate.frame, to: self)
        let minX = safeAreaInsets.left + Tokens.Space.xs
        let maxX = bounds.width - safeAreaInsets.right - Tokens.Space.xs - size.width
        let x = min(max(plate.midX - size.width / 2, minX), max(minX, maxX))
        return CGRect(x: x, y: plate.minY - Tokens.Space.s - size.height, width: size.width, height: size.height)
    }

    private func closeGrid() {
        grid?.removeFromSuperview()
        grid = nil
        strip.panGestureRecognizer.isEnabled = repeating == nil
    }

    // MARK: joystick

    private var pad: JoystickPad?
    private var stickDirection: BarKey?
    private var stickDistance: CGFloat = 0
    private var stickHeld: KeyModifiers?
    private var stickLastSend: CFTimeInterval = 0
    private var stickLink: CADisplayLink?

    private func joystickBegan() {
        let pad = JoystickPad()
        let size = Tokens.Size.joystick
        pad.frame = CGRect(
            x: joystick.frame.midX - size / 2, y: pillCenterY - size / 2, width: size, height: size)
        addSubview(pad)
        self.pad = pad
        stickDirection = nil
        stickDistance = 0
        stickHeld = nil
        haptics.prepare()
        let link = CADisplayLink(target: self, selector: #selector(stickTick(_:)))
        link.add(to: .main, forMode: .common)
        stickLink = link
    }

    /// `offset`: the finger from where it came down.
    private func joystickMoved(_ offset: CGPoint) {
        stickDistance = hypot(offset.x, offset.y)
        let direction = Joystick.direction(dx: offset.x, dy: offset.y, current: stickDirection)
        pad?.show(offset: offset, direction: direction)
        guard direction != stickDirection else { return }
        stickDirection = direction
        haptics.impactOccurred()
        if let direction { sendStick(direction) }
    }

    @objc private func stickTick(_ link: CADisplayLink) {
        guard let direction = stickDirection, let interval = Joystick.interval(distance: stickDistance) else { return }
        if CACurrentMediaTime() - stickLastSend >= interval { sendStick(direction) }
    }

    private func sendStick(_ direction: BarKey) {
        // The first arrow takes the sticky modifiers; the rest of the drag keeps them.
        stickHeld = host?.keyBarSend(direction, held: stickHeld)
        stickLastSend = CACurrentMediaTime()
    }

    private func joystickEnded() {
        stickLink?.invalidate()
        stickLink = nil
        stickDirection = nil
        pad?.removeFromSuperview()
        pad = nil
    }

    // MARK: collapsed groups

    private var popover: GroupPopover?

    private func openPopover(_ group: KeyGroup) {
        closePopover()
        let canAttach = host?.keyBarCanAttach ?? false
        let keys = group.visibleKeys.filter { $0 != .attach || canAttach }
        let popover = GroupPopover(title: Self.title(of: group), buttons: keys.map(makeKey))
        popover.onClose = { [weak self] in self?.closePopover() }
        addSubview(popover)
        self.popover = popover
        // The strip's keys span the bar's full height, past the popover's pill: none of them may
        // take a touch while it is open.
        stripClip.isUserInteractionEnabled = false
        refreshKeys()
        setNeedsLayout()
        UIDevice.current.playInputClick()
        UIAccessibility.post(notification: .layoutChanged, argument: popover)
    }

    private func closePopover() {
        popover?.removeFromSuperview()
        popover = nil
        stripClip.isUserInteractionEnabled = true
    }

    private func cancelInteractions() {
        stopRepeat()
        closeGrid()
        joystickEnded()
        closePopover()
    }

    // MARK: layout

    /// The pills' vertical centre: raised a little when page dots sit under the strip.
    private var pillCenterY: CGFloat {
        guard segments.count > 1 else { return bounds.height / 2 }
        let used = Tokens.Size.key + Tokens.Space.xs + Tokens.Size.pageDot
        return (bounds.height - used) / 2 + Tokens.Size.key / 2
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let height = bounds.height
        let pill = Tokens.Size.key
        let center = pillCenterY
        let pillTop = center - pill / 2
        let leading = safeAreaInsets.left + Tokens.Space.s
        let trailing = bounds.width - safeAreaInsets.right - Tokens.Space.s
        let side = Tokens.Size.touch

        // The end controls draw their glyph in the middle of their frame, so the frame is centred on
        // the pills' line (raised when page dots sit under the strip), as tall as that allows.
        let endHeight = 2 * min(center, height - center)
        let endTop = center - endHeight / 2
        composePill.frame = CGRect(x: leading, y: pillTop, width: pill, height: pill)
        composeButton.frame = CGRect(x: composePill.frame.midX - side / 2, y: endTop, width: side, height: endHeight)
        endPill.frame = CGRect(x: trailing - 2 * side, y: pillTop, width: 2 * side, height: pill)
        joystick.frame = CGRect(x: endPill.frame.minX, y: endTop, width: side, height: endHeight)
        hideButton.frame = CGRect(x: joystick.frame.maxX, y: endTop, width: side, height: endHeight)
        stripPill.frame = CGRect(
            x: composePill.frame.maxX + Tokens.Space.s, y: pillTop,
            width: max(pill, endPill.frame.minX - Tokens.Space.s - composePill.frame.maxX - Tokens.Space.s),
            height: pill)

        // The strip stays clear of the pill's round ends (a plate fits there), and spans the bar's
        // height so every key is a full-height target.
        let stripFrame = CGRect(
            x: stripPill.frame.minX + Tokens.Space.s, y: 0, width: max(0, stripPill.frame.width - 2 * Tokens.Space.s),
            height: height)
        stripClip.frame = stripFrame
        strip.frame = stripClip.bounds
        popover?.frame = stripPill.frame

        // The keys edge to edge, with a wider gap between groups.
        var x: CGFloat = 0
        for index in segments.indices {
            if index > 0 { x += Tokens.Space.l }
            segments[index].start = x
            for button in segments[index].buttons {
                let width = button.keyWidth
                button.frame = CGRect(x: x, y: 0, width: width, height: height)
                button.plateCenterY = center
                x += width
            }
            segments[index].end = x
        }
        strip.contentSize = CGSize(width: x, height: height)
        stops = Self.stops(for: segments, viewport: strip.bounds.width, content: x)
        if strip.contentOffset.x > maxOffset { strip.contentOffset.x = maxOffset }

        let dotsTop = stripPill.frame.maxY
        dots.frame = CGRect(x: stripPill.frame.minX, y: dotsTop, width: stripPill.frame.width, height: height - dotsTop)
        dots.isHidden = segments.count < 2
        updateScrollState()
    }

    private var maxOffset: CGFloat { max(0, strip.contentSize.width - strip.bounds.width) }

    /// Where the strip may come to rest: each group's start, and inside a group wider than the
    /// strip, the key that did not fit on the page before (so a page never starts with half a key).
    private static func stops(for segments: [Segment], viewport: CGFloat, content: CGFloat) -> [CGFloat] {
        let maxOffset = max(0, content - viewport)
        guard viewport > 0 else { return [0] }
        var stops: [CGFloat] = []
        for segment in segments {
            var stop = segment.start
            stops.append(stop)
            while stop + viewport < segment.end - 0.5 {
                let next = segment.buttons.first { $0.frame.maxX > stop + viewport + 0.5 }?.frame.minX ?? segment.end
                // A key wider than the strip: no page inside it.
                guard next > stop + 0.5 else { break }
                stop = next
                stops.append(stop)
            }
        }
        var clamped = stops.map { min($0, maxOffset) } + [0, maxOffset]
        clamped.sort()
        return clamped.reduce(into: []) { result, stop in
            if let last = result.last, stop - last < 0.5 { return }
            result.append(stop)
        }
    }

    func scrollViewWillEndDragging(
        _ scrollView: UIScrollView, withVelocity velocity: CGPoint, targetContentOffset: UnsafeMutablePointer<CGPoint>
    ) {
        guard !stops.isEmpty else { return }
        let current = scrollView.contentOffset.x
        let target = targetContentOffset.pointee.x
        let stop: CGFloat
        if velocity.x > 0.2 {
            stop = stops.first { $0 > current + 1 } ?? stops[stops.count - 1]
        } else if velocity.x < -0.2 {
            stop = stops.last { $0 < current - 1 } ?? stops[0]
        } else {
            stop = stops.min { abs($0 - target) < abs($1 - target) } ?? target
        }
        targetContentOffset.pointee.x = stop
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        updateScrollState()
    }

    /// The page dot of the group most in view, and the fades at the ends that have more keys.
    private func updateScrollState() {
        let start = strip.contentOffset.x
        let end = start + strip.bounds.width
        var best: (index: Int, shown: CGFloat)?
        for (index, segment) in segments.enumerated() {
            let shown = min(end, segment.end) - max(start, segment.start)
            if best == nil || shown > best!.shown + 0.5 { best = (index, shown) }
        }
        dots.current = best?.index ?? 0

        let width = stripClip.bounds.width
        guard width > 0 else { return }
        let edge = min(0.5, Tokens.Space.m / width)
        let opaque = UIColor.black.cgColor
        let clear = UIColor.clear.cgColor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fade.frame = stripClip.bounds
        fade.colors = [start > 0.5 ? clear : opaque, opaque, opaque, start < maxOffset - 0.5 ? clear : opaque]
        fade.locations = [0, NSNumber(value: Double(edge)), NSNumber(value: Double(1 - edge)), 1]
        CATransaction.commit()
    }

    private func configureEndButton(_ button: UIButton, symbol: String, label: String, action: @escaping (KeyBar) -> Void) {
        button.setImage(UIImage(systemName: symbol, withConfiguration: Tokens.UIFonts.symbol), for: .normal)
        button.tintColor = Tokens.UIPalette.ink
        button.accessibilityLabel = label
        button.addAction(UIAction { [weak self] _ in self.map(action) }, for: .touchUpInside)
    }

    #if DEBUG
        /// `TRIKE_DEBUG_KEYBAR`, for simulator screenshots (no taps there): `sticky` (ctrl armed,
        /// alt locked), `busy` (C-c red), `page2` (the second group), `grid` (the ctrl grid up,
        /// C-l lit), `joystick` (its pad, pushed right), `collapsed` (F keys as one button; with
        /// `popover`, its keys popped).
        private func applyDebugState() {
            let flags = DebugLaunch.current.keyBar
            guard !flags.isEmpty else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self, let host, window != nil else { return }
                if flags.contains("sticky") {
                    if host.keyBarActivation(.ctrl) == .off { host.keyBarToggle(.ctrl) }
                    if host.keyBarActivation(.alt) == .off {
                        host.keyBarToggle(.alt)
                        host.keyBarToggle(.alt)
                    }
                    refreshKeys()
                    if let alt = segments.flatMap(\.buttons).first(where: { $0.key == .alt }) {
                        strip.scrollRectToVisible(alt.frame, animated: false)
                    }
                }
                if flags.contains("busy") { interruptible = true }
                if flags.contains("page2"), segments.count > 1 {
                    strip.setContentOffset(CGPoint(x: min(segments[1].start, maxOffset), y: 0), animated: false)
                }
                if flags.contains("popover"), let group = segments.first(where: { !$0.group.expanded })?.group {
                    openPopover(group)
                }
                if flags.contains("grid"), let ctrl = segments.flatMap(\.buttons).first(where: { $0.key == .ctrl }) {
                    strip.scrollRectToVisible(ctrl.frame, animated: false)
                    layoutIfNeeded()
                    let grid = ChordGrid(chords: KeyBarConfig.ctrlGrid)
                    addSubview(grid)
                    grid.frame = gridFrame(above: ctrl, size: grid.intrinsicContentSize)
                    grid.highlighted = 4
                    self.grid = grid
                }
                if flags.contains("joystick") {
                    joystickBegan()
                    joystickMoved(CGPoint(x: 30, y: -6))
                    stickLink?.invalidate()
                    stickLink = nil
                }
            }
        }
    #endif
}

// MARK: - Pieces

/// The strip: a touch on a key reaches it at once (no scroll-view delay, so a held arrow starts
/// its repeat on time), and a drag that starts on a key still scrolls.
final class KeyStrip: UIScrollView {
    override func touchesShouldCancel(in view: UIView) -> Bool { true }
}

/// One key: a plate with an SF Symbol or a short label. The button spans the bar's height and
/// half a gap on either side of its plate, so the hit target is at least 44 pt each way.
final class KeyButton: UIControl {
    /// Nil for a collapsed group's button.
    let key: BarKey?
    let plate = UIView()
    private let label = UILabel()
    private let icon = UIImageView()
    private let face: Face

    enum Face {
        case symbol(String)
        case text(String)
        case chord(String)
    }

    /// The plate's (and the glyph's) vertical centre in the button: the pill's.
    var plateCenterY: CGFloat = 0 {
        didSet { if plateCenterY != oldValue { setNeedsLayout() } }
    }

    /// For a modifier: off, armed (`keyOn`, accent glyph) or locked (accent plate).
    var activation: StickyModifier.Activation = .off {
        didSet { if activation != oldValue { refresh() } }
    }

    /// C-c while the program works or waits: its label turns red.
    var alarming = false {
        didSet { if alarming != oldValue { refresh() } }
    }

    init(key: BarKey) {
        self.key = key
        let (face, label) = Self.face(for: key)
        self.face = face
        super.init(frame: .zero)
        setUp(accessibilityLabel: label)
    }

    init(groupTitle: String) {
        key = nil
        face = .text(groupTitle)
        super.init(frame: .zero)
        setUp(accessibilityLabel: groupTitle)
        accessibilityHint = String(localized: "Shows this group's keys.")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setUp(accessibilityLabel: String) {
        plate.isUserInteractionEnabled = false
        plate.layer.cornerRadius = Tokens.Radius.key
        plate.layer.cornerCurve = .continuous
        addSubview(plate)
        switch face {
        case .symbol(let name):
            icon.image = UIImage(systemName: name, withConfiguration: Tokens.UIFonts.symbol)
            icon.contentMode = .center
            plate.addSubview(icon)
        case .text(let text), .chord(let text):
            label.text = text
            label.font =
                switch face {
                case .chord: Tokens.UIFonts.chord
                case .text(let text) where text.count == 1: Tokens.UIFonts.character
                default: Tokens.UIFonts.key
                }
            label.textAlignment = .center
            label.lineBreakMode = .byTruncatingMiddle
            plate.addSubview(label)
        }
        isAccessibilityElement = true
        self.accessibilityLabel = accessibilityLabel
        refresh()
    }

    /// The key's width on the strip: a 44 pt target for a glyph, wider for a longer label.
    var keyWidth: CGFloat {
        switch face {
        case .symbol: return Tokens.Size.touch
        case .text, .chord:
            let text = label.intrinsicContentSize.width
            return min(max(Tokens.Size.touch, ceil(text) + 2 * Tokens.Space.m), 4 * Tokens.Size.touch)
        }
    }

    override var isHighlighted: Bool {
        didSet { if isHighlighted != oldValue { refresh() } }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Inside the pill, with half a gap to either neighbour.
        let height = Tokens.Size.key - 2 * Tokens.Space.xs
        plate.frame = CGRect(
            x: Tokens.Size.keyGap / 2, y: plateCenterY - height / 2, width: max(0, bounds.width - Tokens.Size.keyGap),
            height: height)
        icon.frame = plate.bounds
        label.frame = plate.bounds.insetBy(dx: Tokens.Space.xs, dy: 0)
    }

    private func refresh() {
        let fill: UIColor
        let ink: UIColor
        switch activation {
        case .locked:
            fill = Tokens.UIPalette.accent
            ink = Tokens.UIPalette.onAccent
        case .armed:
            fill = isHighlighted ? Tokens.UIPalette.keyDown : Tokens.UIPalette.keyOn
            ink = Tokens.UIPalette.accent
        case .off:
            fill = isHighlighted ? Tokens.UIPalette.keyDown : .clear
            ink = alarming ? Tokens.UIPalette.danger : Tokens.UIPalette.ink
        }
        plate.backgroundColor = fill
        label.textColor = ink
        icon.tintColor = ink
        accessibilityTraits = activation == .off ? .keyboardKey : [.keyboardKey, .selected]
        accessibilityValue =
            switch activation {
            case .off: nil
            case .armed: String(localized: "Armed")
            case .locked: String(localized: "Locked")
            }
        if key?.isModifier == true {
            accessibilityHint = String(localized: "Applies to the next key. Activate it twice quickly to lock it.")
        }
    }

    /// What a key shows and what VoiceOver calls it. Key caps (esc, F5, C-c) stay as they are in
    /// every language, like the keys on a keyboard.
    static func face(for key: BarKey) -> (Face, String) {
        switch key {
        case .esc: (.text("esc"), String(localized: "Escape"))
        case .tab: (.symbol("arrow.right.to.line"), String(localized: "Tab Key"))
        case .enter: (.symbol("return"), String(localized: "Return"))
        case .backspace: (.symbol("delete.left"), String(localized: "Delete"))
        case .up: (.symbol("arrow.up"), String(localized: "Up Arrow"))
        case .down: (.symbol("arrow.down"), String(localized: "Down Arrow"))
        case .left: (.symbol("arrow.left"), String(localized: "Left Arrow"))
        case .right: (.symbol("arrow.right"), String(localized: "Right Arrow"))
        case .home: (.text("home"), String(localized: "Home"))
        case .end: (.text("end"), String(localized: "End"))
        case .pageUp: (.text("pgup"), String(localized: "Page Up"))
        case .pageDown: (.text("pgdn"), String(localized: "Page Down"))
        case .ctrl: (.symbol("control"), String(localized: "Control"))
        case .alt: (.symbol("option"), String(localized: "Option"))
        case .shift: (.symbol("shift"), String(localized: "Shift"))
        case .text(let text): (.text(text), text)
        case .function(let number): (.text("F\(number)"), "F\(number)")
        case .chord(let chord): (.chord(chord.displayLabel), spoken(chord))
        case .paste: (.symbol("doc.on.clipboard"), String(localized: "Paste"))
        case .attach: (.symbol("paperclip"), String(localized: "Attach"))
        }
    }

    /// "Control-C", "Option-X", "Control-Shift-Tab Key": a recorded label as recorded.
    static func spoken(_ chord: Chord) -> String {
        if let label = chord.label, !label.trimmingCharacters(in: .whitespaces).isEmpty { return label }
        var parts: [String] = []
        if chord.ctrl { parts.append(String(localized: "Control")) }
        if chord.alt { parts.append(String(localized: "Option")) }
        if chord.shift { parts.append(String(localized: "Shift")) }
        let key: String =
            switch chord.key {
            case .text(let text): text.uppercased()
            default: face(for: chord.key).1
            }
        return (parts + [key]).joined(separator: "-")
    }
}

/// One dot per group under the strip; the group most in view is `ink`.
final class PageDots: UIView {
    var count = 0 {
        didSet { if count != oldValue { rebuild() } }
    }
    var current = 0 {
        didSet { if current != oldValue { refresh() } }
    }
    private var dots: [UIView] = []

    private func rebuild() {
        dots.forEach { $0.removeFromSuperview() }
        dots = (0..<count).map { _ in
            let dot = UIView()
            dot.layer.cornerRadius = Tokens.Size.pageDot / 2
            dot.isUserInteractionEnabled = false
            addSubview(dot)
            return dot
        }
        refresh()
        setNeedsLayout()
    }

    private func refresh() {
        for (index, dot) in dots.enumerated() {
            dot.backgroundColor = index == current ? Tokens.UIPalette.ink : Tokens.UIPalette.dotOff
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = Tokens.Size.pageDot
        let gap = Tokens.Size.pageDot
        let total = CGFloat(dots.count) * size + CGFloat(max(0, dots.count - 1)) * gap
        var x = (bounds.width - total) / 2
        for dot in dots {
            dot.frame = CGRect(x: x, y: (bounds.height - size) / 2, width: size, height: size)
            x += size + gap
        }
    }
}

/// The 3 × 3 chords over ctrl: a slide lights a cell, lifting sends it.
final class ChordGrid: UIView {
    let chords: [Chord]
    private var cells: [UIView] = []
    private var labels: [UILabel] = []
    private static let columns = 3
    private static let cell = CGSize(width: Tokens.Size.key + Tokens.Space.m, height: Tokens.Size.key)

    var highlighted: Int? {
        didSet { if highlighted != oldValue { refresh() } }
    }

    init(chords: [Chord]) {
        self.chords = chords
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        backgroundColor = Tokens.UIPalette.raised
        layer.cornerRadius = Tokens.Radius.card
        layer.cornerCurve = .continuous
        layer.borderWidth = Tokens.Size.hairline
        layer.shadowOpacity = 1
        layer.shadowRadius = Tokens.Elevation.radius
        layer.shadowOffset = CGSize(width: 0, height: Tokens.Elevation.y)
        for chord in chords {
            let cell = UIView()
            cell.layer.cornerRadius = Tokens.Radius.key
            cell.layer.cornerCurve = .continuous
            let label = UILabel()
            label.text = chord.displayLabel
            label.font = Tokens.UIFonts.chord
            label.textAlignment = .center
            cell.addSubview(label)
            addSubview(cell)
            cells.append(cell)
            labels.append(label)
        }
        refresh()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: ChordGrid, _) in self.refresh() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private var rows: Int { (chords.count + Self.columns - 1) / Self.columns }

    override var intrinsicContentSize: CGSize {
        let gap = Tokens.Size.keyGap
        let pad = Tokens.Space.s
        return CGSize(
            width: CGFloat(Self.columns) * Self.cell.width + CGFloat(Self.columns - 1) * gap + 2 * pad,
            height: CGFloat(rows) * Self.cell.height + CGFloat(rows - 1) * gap + 2 * pad)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        for (index, cell) in cells.enumerated() {
            cell.frame = frame(ofCell: index)
            labels[index].frame = cell.bounds
        }
        layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: layer.cornerRadius).cgPath
    }

    private func frame(ofCell index: Int) -> CGRect {
        let gap = Tokens.Size.keyGap
        let pad = Tokens.Space.s
        let column = index % Self.columns
        let row = index / Self.columns
        return CGRect(
            x: pad + CGFloat(column) * (Self.cell.width + gap), y: pad + CGFloat(row) * (Self.cell.height + gap),
            width: Self.cell.width, height: Self.cell.height)
    }

    /// The cell under `point` (in the grid's coordinates): anywhere on the grid counts, gaps and
    /// rim going to the nearest cell; off the grid, none.
    func index(at point: CGPoint) -> Int? {
        guard bounds.contains(point) else { return nil }
        let gap = Tokens.Size.keyGap
        let pad = Tokens.Space.s
        let column = Int((point.x - pad + gap / 2) / (Self.cell.width + gap))
        let row = Int((point.y - pad + gap / 2) / (Self.cell.height + gap))
        let index = min(max(row, 0), rows - 1) * Self.columns + min(max(column, 0), Self.columns - 1)
        return chords.indices.contains(index) ? index : nil
    }

    private func refresh() {
        layer.borderColor = Tokens.UIPalette.line.resolvedColor(with: traitCollection).cgColor
        layer.shadowColor = Tokens.UIPalette.shadow.resolvedColor(with: traitCollection).cgColor
        for (index, cell) in cells.enumerated() {
            let lit = index == highlighted
            cell.backgroundColor = lit ? Tokens.UIPalette.accent : .clear
            labels[index].textColor = lit ? Tokens.UIPalette.onAccent : Tokens.UIPalette.ink
        }
    }
}

/// The joystick's button: reports a press, the finger's travel from where it came down, and the
/// lift. VoiceOver gets the four arrows as actions instead.
final class JoystickControl: UIView {
    var onBegin: (() -> Void)?
    var onMove: ((CGPoint) -> Void)?
    var onEnd: (() -> Void)?
    var onAccessibilityArrow: ((BarKey) -> Void)?
    private let icon = UIImageView()
    private var origin: CGPoint?

    /// Taken off screen mid-press (the keyboard went away): the press is over; the bar ends its
    /// side of it (`KeyBar.cancelInteractions`).
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            origin = nil
            icon.alpha = 1
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isExclusiveTouch = true
        icon.image = UIImage(systemName: "dpad", withConfiguration: Tokens.UIFonts.symbol)
        icon.tintColor = Tokens.UIPalette.ink
        icon.contentMode = .center
        addSubview(icon)
        isAccessibilityElement = true
        accessibilityLabel = String(localized: "Arrow Keys")
        accessibilityHint = String(localized: "Hold and drag to send arrow keys; farther is faster.")
        accessibilityCustomActions = [
            (BarKey.up, String(localized: "Up Arrow")), (.down, String(localized: "Down Arrow")),
            (.left, String(localized: "Left Arrow")), (.right, String(localized: "Right Arrow")),
        ].map { key, name in
            UIAccessibilityCustomAction(name: name) { [weak self] _ in
                self?.onAccessibilityArrow?(key)
                return true
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        icon.frame = bounds
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard origin == nil, let touch = touches.first else { return }
        origin = touch.location(in: self)
        icon.alpha = 0
        onBegin?()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let origin, let touch = touches.first else { return }
        let point = touch.location(in: self)
        onMove?(CGPoint(x: point.x - origin.x, y: point.y - origin.y))
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        finish()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        finish()
    }

    private func finish() {
        guard origin != nil else { return }
        origin = nil
        icon.alpha = 1
        onEnd?()
    }
}

/// The 64 pt pad under a held joystick: the quarter in the direction being sent lights up in
/// `accent`, and the knob follows the finger (up to the pad's rim).
final class JoystickPad: UIView {
    private let wedge = CAShapeLayer()
    private let knob = UIView()
    private var direction: BarKey?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = Tokens.UIPalette.raised
        layer.borderWidth = Tokens.Size.hairline
        layer.shadowOpacity = 1
        layer.shadowRadius = Tokens.Elevation.radius
        layer.shadowOffset = CGSize(width: 0, height: Tokens.Elevation.y)
        layer.addSublayer(wedge)
        knob.backgroundColor = Tokens.UIPalette.keyDown
        knob.layer.borderWidth = Tokens.Size.hairline
        addSubview(knob)
        refresh()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: JoystickPad, _) in self.refresh() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private var knobOffset: CGPoint = .zero

    func show(offset: CGPoint, direction: BarKey?) {
        // The knob travels to the rim at most.
        let reach = (Tokens.Size.joystick - Tokens.Size.joystickKnob) / 2
        let distance = hypot(offset.x, offset.y)
        let scale = distance > reach ? reach / distance : 1
        knobOffset = CGPoint(x: offset.x * scale, y: offset.y * scale)
        self.direction = direction
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = bounds.width / 2
        layer.shadowPath = UIBezierPath(ovalIn: bounds).cgPath
        let size = Tokens.Size.joystickKnob
        knob.frame = CGRect(
            x: bounds.midX - size / 2 + knobOffset.x, y: bounds.midY - size / 2 + knobOffset.y, width: size,
            height: size)
        knob.layer.cornerRadius = size / 2
        wedge.frame = bounds
        wedge.path = direction.map(wedgePath)
    }

    /// The quarter of the pad's rim around `direction`: a ring segment outside the knob's rest.
    private func wedgePath(_ direction: BarKey) -> CGPath {
        let angle: CGFloat =
            switch direction {
            case .right: 0
            case .down: .pi / 2
            case .left: .pi
            default: -.pi / 2
            }
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let outer = bounds.width / 2
        let inner = Tokens.Size.joystickKnob / 2 + Tokens.Space.xs
        let path = UIBezierPath(
            arcCenter: center, radius: outer, startAngle: angle - .pi / 4, endAngle: angle + .pi / 4, clockwise: true)
        path.addArc(
            withCenter: center, radius: inner, startAngle: angle + .pi / 4, endAngle: angle - .pi / 4, clockwise: false)
        path.close()
        return path.cgPath
    }

    private func refresh() {
        layer.borderColor = Tokens.UIPalette.line.resolvedColor(with: traitCollection).cgColor
        layer.shadowColor = Tokens.UIPalette.shadow.resolvedColor(with: traitCollection).cgColor
        knob.layer.borderColor = Tokens.UIPalette.line.resolvedColor(with: traitCollection).cgColor
        wedge.fillColor = Tokens.UIPalette.accent.resolvedColor(with: traitCollection).cgColor
    }
}

/// A collapsed group's keys, popped over the strip: its keys, and a close button.
final class GroupPopover: UIView {
    let buttons: [KeyButton]
    var onClose: (() -> Void)?
    private let close = UIButton(type: .system)
    private let scroll = KeyStrip()

    init(title: String, buttons: [KeyButton]) {
        self.buttons = buttons
        super.init(frame: .zero)
        backgroundColor = Tokens.UIPalette.raised
        layer.borderWidth = Tokens.Size.hairline
        close.setImage(UIImage(systemName: "xmark", withConfiguration: Tokens.UIFonts.symbol), for: .normal)
        close.tintColor = Tokens.UIPalette.muted
        close.accessibilityLabel = String(localized: "Close \(title)")
        close.addAction(UIAction { [weak self] _ in self?.onClose?() }, for: .touchUpInside)
        addSubview(close)
        scroll.showsHorizontalScrollIndicator = false
        scroll.delaysContentTouches = false
        buttons.forEach(scroll.addSubview)
        addSubview(scroll)
        accessibilityLabel = title
        refresh()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: GroupPopover, _) in self.refresh() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// The pill is key-high; a touch just above or below it still reaches its keys (a 44 pt
    /// target), not the strip's keys hidden under it.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.insetBy(dx: 0, dy: min(0, (bounds.height - Tokens.Size.touch) / 2)).contains(point)
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard isUserInteractionEnabled, !isHidden, alpha > 0.01, self.point(inside: point, with: event) else {
            return nil
        }
        let clamped = CGPoint(x: point.x, y: min(max(point.y, bounds.minY), bounds.maxY - 1))
        return super.hitTest(clamped, with: event)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = bounds.height / 2
        let side = min(Tokens.Size.touch, bounds.width)
        close.frame = CGRect(x: Tokens.Space.xs, y: 0, width: side, height: bounds.height)
        scroll.frame = CGRect(
            x: close.frame.maxX, y: 0, width: max(0, bounds.width - close.frame.maxX - Tokens.Space.s),
            height: bounds.height)
        var x: CGFloat = 0
        for button in buttons {
            let width = button.keyWidth
            button.frame = CGRect(x: x, y: 0, width: width, height: bounds.height)
            button.plateCenterY = bounds.height / 2
            x += width
        }
        scroll.contentSize = CGSize(width: x, height: bounds.height)
    }

    private func refresh() {
        layer.borderColor = Tokens.UIPalette.line.resolvedColor(with: traitCollection).cgColor
    }
}

/// The look of the app's floating controls in UIKit (`floatingSurface`): `floating` over a
/// material, a hairline `line` rim, the light-mode shadow; a capsule (a circle when square).
/// Decoration only: the controls lie over it.
final class FloatingPill: UIView {
    private let blur = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))
    private let fill = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        blur.clipsToBounds = true
        blur.layer.borderWidth = Tokens.Size.hairline
        fill.backgroundColor = Tokens.UIPalette.floating
        blur.contentView.addSubview(fill)
        addSubview(blur)
        layer.shadowOpacity = 1
        layer.shadowRadius = Tokens.Elevation.radius
        layer.shadowOffset = CGSize(width: 0, height: Tokens.Elevation.y)
        refresh()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: FloatingPill, _) in self.refresh() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let radius = min(bounds.width, bounds.height) / 2
        blur.frame = bounds
        blur.layer.cornerRadius = radius
        fill.frame = blur.contentView.bounds
        layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: radius).cgPath
    }

    private func refresh() {
        blur.layer.borderColor = Tokens.UIPalette.line.resolvedColor(with: traitCollection).cgColor
        layer.shadowColor = Tokens.UIPalette.shadow.resolvedColor(with: traitCollection).cgColor
    }
}
