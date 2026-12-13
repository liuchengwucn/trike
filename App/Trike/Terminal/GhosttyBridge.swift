// The only file that imports GhosttyTerminal: switching renderers means rewriting this file.
import GameController
import GhosttyTerminal
import Observation
import SwiftUI
import TrikeSession
import UIKit

/// How every terminal looks (Settings → Appearance), set by `AppModel`: every bridge follows it,
/// live ones at once.
struct TerminalLook: Equatable {
    /// The library theme for the phone's current appearance; nil: the Mac's colors (the stream's).
    var colors: LibraryTheme?
    /// Ghostty's `font-family` list, first choice first.
    var fontFamilies: [String]
    /// Points (`AppearanceSettings.fontSizes`).
    var fontSize: Int

    static let standard = TerminalLook(
        colors: nil, fontFamilies: AppearanceSettings.TerminalFont.jetBrainsMono.families,
        fontSize: AppearanceSettings.defaultFontSize)
}

/// `TerminalRenderer` on libghostty-spm (2.2.2026120701): an `InMemoryTerminalSession` drawn by
/// a `UITerminalView`, with the host (BlockSession) moving the bytes.
@MainActor
@Observable
final class GhosttyBridge: TerminalRenderer {
    /// The look of every terminal. Changing it restyles the live ones: colors through
    /// `controller.setTheme`, the font family through `setTerminalConfiguration` (Ghostty reloads
    /// its fonts on a config change), the size through the `set_font_size` binding action, so no
    /// surface is rebuilt and nothing is reseeded; the grid change goes out as one resize through
    /// the debounced sizes.
    static var look = TerminalLook.standard {
        didSet {
            guard look != oldValue else { return }
            if look.fontSize != oldValue.fontSize || look.fontFamilies != oldValue.fontFamilies {
                lastCellSize = nil
            }
            for bridge in live.allObjects { bridge.apply(look, after: oldValue) }
        }
    }
    /// The Mac's colors as last seen on any block (set by `AppModel`): a new terminal shows them
    /// until its own `theme` arrives, so opening a tab doesn't flash Ghostty's built-in colors.
    static var expectedMacTheme: RexTheme?

    /// The paper a terminal about to open will most likely have: the library theme's, else the
    /// Mac's remembered background, else black. For the page before any terminal exists.
    static var expectedPaper: UIColor {
        guard let hex = look.colors?.background ?? expectedMacTheme?.background else { return .black }
        let (red, green, blue) = LibraryTheme.rgb(hex)
        return UIColor(red: CGFloat(red), green: CGFloat(green), blue: CGFloat(blue), alpha: 1)
    }

    /// A hardware keyboard's ⌘= / ⌘- / ⌘0 moved one terminal's size: the size, in whole points
    /// within the setting's range, for every terminal (set by `AppModel`).
    static var onFontSizeChosen: ((Int) -> Void)?
    /// Every bridge alive, for `look`.
    private static let live = NSHashTable<GhosttyBridge>.weakObjects()

    /// Ghostty's size for `points`. Ghostty sizes fonts for 96 DPI on every platform but macOS
    /// (72 DPI there), so a point size has to be scaled by 72/96 to come out at that size on iOS;
    /// a plain 13 draws like 17.3 pt.
    static func ghosttySize(_ points: Int) -> Float { Float(points) * 72 / 96 }

    /// The reverse of `ghosttySize`, rounded to whole points.
    static func points(_ ghosttySize: Float) -> Int { Int((ghosttySize * 96 / 72).rounded()) }

    /// The fonts as Ghostty's per-controller overrides: the families, and `font-size` at the
    /// default size (what ⌘0 goes back to; each surface holds the chosen size itself).
    private static func fontConfiguration(_ look: TerminalLook) -> TerminalConfiguration {
        TerminalConfiguration { builder in
            builder.withFontSize(ghosttySize(AppearanceSettings.defaultFontSize))
            for family in look.fontFamilies { builder.withFontFamily(family) }
        }
    }

    /// Live output goes through `receiveReplay` too, so libghostty drops the replies its parser
    /// would generate (DA, DECRPM, DSR, OSC colour queries, …). That use for live output is not
    /// documented by the library; if it misbehaves on the device, set this to false: live output
    /// then goes through `receive`, and BlockSession's ReplyFilter drops the replies (as
    /// `trike-cli mirror` does).
    static let replayLiveOutput = true

    /// Ghostty's configuration: its defaults, with the clipboard rules spelled out. A program's
    /// OSC 52 write lands on the clipboard at once. Ghostty answers no read itself: its replay path
    /// drops reads, and it would read the pasteboard before asking. The bridge asks first
    /// (`askClipboardRead`).
    private static let configSource = TerminalConfiguration.default
        .custom("clipboard-write", "allow")
        .custom("clipboard-read", "deny")
        .rendered

    let input: AsyncStream<[UInt8]>
    /// The grid sizes, passed on once stable for `DebouncedSizes.standardQuiet` (with
    /// `SizePolicy`'s own wait, a resize goes out about 250 ms after the area settles). Each bridge
    /// has its own stream: a bridge serves one `BlockSession`.
    let sizes: AsyncStream<GridSize>
    let view: TrikeTerminalView

    fileprivate let inputSink: AsyncStream<[UInt8]>.Continuation
    private let inputTap: InputTap
    private let sizeSink: AsyncStream<GridSize>.Continuation
    private let session: InMemoryTerminalSession
    private let controller: TerminalController

    /// The terminal's background color (Ghostty's built-in one until a Rex theme sets another),
    /// for the page around the terminal.
    private(set) var background: UIColor

    /// One cell in points, from the latest grid metrics; estimated from the font size before the
    /// first (`estimatedCellSize`). The window page decides with it whether every pane fits.
    private(set) var cellSize: CGSize = GhosttyBridge.lastCellSize ?? GhosttyBridge.estimatedCellSize
    /// A cell of the terminal font before any metrics, on the large side (0.62 × 1.32 of the size;
    /// Ghostty measures 8 × 17 pt at 13 pt), so a window is not drawn whole only to be split up
    /// again once the real size is known.
    static var estimatedCellSize: CGSize {
        let size = CGFloat(look.fontSize)
        return CGSize(width: 0.62 * size, height: 1.32 * size)
    }
    /// The cell size any bridge measured last (every pane uses the same font); nil again after a
    /// font change.
    static var lastCellSize: CGSize?
    /// Ghostty's padding inside a surface (its default `window-padding-x` / `-y`: 2 pt a side).
    static let surfacePadding = CGSize(width: 4, height: 4)

    /// The ✎ key in front of the key bar.
    var onToggleCompose: (() -> Void)? {
        get { view.onToggleCompose }
        set { view.onToggleCompose = newValue }
    }

    /// The terminal was touched or took the keyboard: it becomes the page's local focus.
    var onActivate: (() -> Void)? {
        get { view.onActivate }
        set { view.onActivate = newValue }
    }

    /// A horizontal swipe across the terminal: +1 to the next pane (finger moved left), −1 to the
    /// previous. Nil: no swipe is recognized.
    var onSwipe: ((Int) -> Void)? {
        get { view.paneSwipe.onSwipe }
        set { view.paneSwipe.onSwipe = newValue }
    }

    /// A two-finger pinch on the terminal (its scale since the pinch began); nil: a pinch does
    /// nothing. The page turns it into a font size for every pane once the pinch ends.
    var onPinch: ((PinchZoom.Phase) -> Void)? {
        get { view.pinchZoom.onPinch }
        set { view.pinchZoom.onPinch = newValue }
    }

    /// A link was tapped in the terminal (`TerminalSurfaceOpenURLDelegate`): its text and kind. The
    /// page shows `LinkSheet` (or opens a `file://` link's file); nothing opens by itself.
    var onOpenURL: ((String, TerminalLinkKind) -> Void)?

    /// A plain tap landed on something that looks like a file path: the page checks it
    /// on the Mac and opens it. The tap has already done what a tap does (the click, the keyboard);
    /// nothing waits for this. Never while a program captures the mouse.
    var onPathTap: ((PathCandidate) -> Void)?

    /// The grid from the latest metrics (columns, rows); nil before the first.
    @ObservationIgnored private(set) var grid: (columns: Int, rows: Int)?

    /// The block's colors from the last `theme` (the Mac's); nil before the first. Shown while the
    /// look has no library theme.
    private var macTheme: RexTheme?
    /// The surface was just built (or there is none yet): its first font-size report is its
    /// starting size, not a keyboard zoom.
    private var surfaceFresh = true
    #if DEBUG
        /// The surface, for `debugPasteWithProtection`.
        @ObservationIgnored private weak var debugSurface: GhosttyTerminal.TerminalSurface?
    #endif

    init() {
        let (input, inputSink) = AsyncStream.makeStream(of: [UInt8].self)
        let (rawSizes, sizeSink) = AsyncStream.makeStream(of: GridSize.self, bufferingPolicy: .bufferingNewest(1))
        self.input = input
        self.inputSink = inputSink
        self.sizes = DebouncedSizes(upstream: rawSizes, quiet: DebouncedSizes.standardQuiet).sizes
        self.sizeSink = sizeSink
        // Both closures run on Ghostty's IO thread. `write` carries the user's input together with
        // the terminal's automatic replies; the stream keeps their order. The grid size comes from
        // the main-thread delegate below instead: `resize` reports 0 for the cell size.
        let inputTap = InputTap()
        self.inputTap = inputTap
        session = InMemoryTerminalSession(
            write: { data in
                inputSink.yield([UInt8](data))
                inputTap.fire(data)
            },
            resize: { _ in })
        // Following the Mac: an empty theme, Ghostty's built-in colors (the same ones Rex calls
        // "built-in"), until a Rex `theme` message arrives.
        let look = Self.look
        let controller = TerminalController(
            configSource: .generated(Self.configSource),
            theme: look.colors.map(Self.terminalTheme) ?? TerminalTheme(),
            terminalConfiguration: Self.fontConfiguration(look))
        self.controller = controller
        background = UIColor(controller.backgroundColor)
        view = TrikeTerminalView(frame: .zero)
        // A key the terminal cannot take as a key press (no surface yet) goes out as bytes.
        view.sendBytes = { bytes in
            inputSink.yield(bytes)
            inputTap.fire(Data(bytes))
        }
        view.configuration = TerminalSurfaceOptions(
            backend: .inMemory(session), fontSize: Self.ghosttySize(look.fontSize))
        view.controller = controller
        view.delegate = self
        view.onPlainTap = { [weak self] point in self?.plainTap(at: point) }
        Self.live.add(self)
        // Following the Mac: start in its remembered colors rather than Ghostty's built-in ones;
        // the block's own `theme` replaces them as soon as it arrives.
        if look.colors == nil, let expected = Self.expectedMacTheme {
            macTheme = expected
            showColors()
        }
        #if DEBUG
            if DebugLaunch.current.keyBar.contains("light") { applyTheme(RexTheme()) }
        #endif
    }

    /// Ends both streams, so the session's input pump and the size debouncer finish too.
    deinit {
        inputSink.finish()
        sizeSink.finish()
    }

    /// Bytes as if typed (the dock's Return).
    func send(_ bytes: [UInt8]) {
        inputSink.yield(bytes)
        onInput?()
    }

    func feed(_ bytes: [UInt8]) {
        for selection in clipboardReads.scan(bytes) { askClipboardRead(selection: selection) }
        if Self.replayLiveOutput {
            session.receiveReplay(Data(bytes))
        } else {
            session.receive(Data(bytes))
        }
        noteOutput()
    }

    /// Finds programs' clipboard reads in live output; started over by a new screen.
    @ObservationIgnored private var clipboardReads = ClipboardReadScanner()

    /// A program's clipboard read, or a paste that paste protection held back, for the page to ask
    /// about. Nil: reads are refused and pastes go ahead, as without a host to ask.
    var onClipboardQuestion: ((ClipboardQuestion) -> Void)?

    /// The user's input went to the terminal (keys, paste, mouse; not focus reports, nor the
    /// bridge's own clipboard answers), at most once per main-queue turn.
    var onInput: (() -> Void)? {
        get { inputTap.handler }
        set { inputTap.handler = newValue }
    }

    /// Bumped (at most every `contentRevisionInterval`, inside an animation) after output reached
    /// the terminal. The page reads it while the software keyboard covers the pane's bottom, so
    /// its slide follows the cursor; nothing reads it otherwise.
    private(set) var contentRevision = 0
    @ObservationIgnored private var contentRevisionPending = false
    private static let contentRevisionInterval: Duration = .milliseconds(100)

    private func noteOutput() {
        guard !contentRevisionPending else { return }
        contentRevisionPending = true
        // Late enough for the output to have been parsed (and the cursor moved).
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.contentRevisionInterval)
            guard let self else { return }
            contentRevisionPending = false
            withAnimation(.snappy(duration: 0.2)) { contentRevision &+= 1 }
        }
    }

    /// The lowest content on screen, in the view's points from its top: the bottom of the cursor's
    /// row or of the last row with visible text, whichever is lower (a full-screen program that
    /// hides the cursor and draws to the bottom reaches the last row). The cursor comes from the
    /// text input geometry (`caretRect`, Ghostty's IME point: the cursor cell), the rows from
    /// `readViewportText`. Nil without a surface.
    func contentBottom() -> CGFloat? {
        guard view.window != nil else { return nil }
        let caret = view.caretRect(for: view.endOfDocument)
        guard caret.height > 0, caret.maxY > 0 else { return nil }
        var bottom = caret.maxY
        if let text = session.readViewportText() {
            let rows = text.split(separator: "\n", omittingEmptySubsequences: false)
            if let last = rows.lastIndex(where: { row in row.contains { !$0.isWhitespace } }) {
                bottom = max(bottom, Self.surfacePadding.height / 2 + CGFloat(last + 1) * caret.height)
            }
        }
        return bottom
    }

    /// The viewport's text, one line per row (`readViewportText`); nil without a surface.
    /// Terminal content: never logged.
    func viewportText() -> String? {
        session.readViewportText()
    }

    /// Gives the keyboard back to the terminal (its keys and key bar).
    func focusTerminal() {
        view.acquireProgrammaticFocus()
    }

    /// The terminal as it looks now, for the freeze overlay while the screen is rebuilt: the
    /// surface's last presented frame. Nil while the view has no window or no size.
    func snapshot() -> UIImage? {
        view.snapshotImage()
    }

    /// Returns once the bytes fed so far have been parsed (before fading an overlay out).
    /// `waitForPendingOutput()` blocks, but is meant for the main thread (it drives Ghostty's
    /// mailbox while it waits), so it runs right here. Then about two frames for the renderer to
    /// present them; 150 ms when the surface is not attached yet (it returns false then).
    func waitForDrawn() async {
        let parsed = session.waitForPendingOutput()
        try? await Task.sleep(for: .milliseconds(parsed ? 34 : 150))
    }

    func replaceScreen(with seed: [UInt8]) {
        // One call: the reset and the new screen are parsed under one lock, no blank frame.
        session.receiveReplay(Data([0x1B, 0x63] + seed))
        // The reset's ESC ends any sequence the live output left open.
        clipboardReads = ClipboardReadScanner()
        noteOutput()
    }

    func applyTheme(_ theme: RexTheme) {
        #if DEBUG
            // TRIKE_DEBUG_KEYBAR=light: a light paper (the page and the key bar go light with it),
            // for screenshots; the Mac's colors are dark.
            if DebugLaunch.current.keyBar.contains("light"), theme.background != "#f7f7f5" {
                return applyTheme(RexTheme(foreground: "#1c1c1e", background: "#f7f7f5", cursor: "#1c1c1e"))
            }
        #endif
        macTheme = theme
        // A library theme is shown instead; the Mac's colors are kept for when it is turned off.
        guard Self.look.colors == nil else { return }
        showColors()
    }

    /// The look's library theme, else the Mac's colors (Ghostty's built-in ones before the first
    /// `theme`, or for Rex's default colors).
    private func showColors() {
        defer { background = UIColor(controller.backgroundColor) }
        if let library = Self.look.colors {
            controller.setTheme(Self.terminalTheme(library))
            return
        }
        guard let theme = macTheme,
            theme.foreground != nil || theme.background != nil || theme.cursor != nil || !theme.palette.isEmpty
        else {
            controller.setTheme(TerminalTheme())
            return
        }
        let colors = TerminalConfiguration { builder in
            if let foreground = theme.foreground { builder.withForeground(foreground) }
            if let background = theme.background { builder.withBackground(background) }
            if let cursor = theme.cursor { builder.withCursorColor(cursor) }
            for (index, color) in theme.palette.sorted(by: { $0.key < $1.key }) {
                builder.withPalette(index, color: color)
            }
        }
        // The same colors whatever the phone's appearance: they are the Mac's.
        controller.setTheme(TerminalTheme(light: colors, dark: colors))
    }

    /// A library theme as Ghostty colors. The model has already picked the dark or the light theme
    /// for the phone's appearance, so both variants are that one: the terminal view's own
    /// appearance is the page's (which follows the paper, so it could never switch back), not the
    /// phone's.
    private static func terminalTheme(_ theme: LibraryTheme) -> TerminalTheme {
        let colors = TerminalConfiguration { builder in
            builder.withBackground(theme.background)
            builder.withForeground(theme.foreground)
            if let cursor = theme.colors.cursor { builder.withCursorColor(cursor) }
            if let cursorText = theme.cursorText { builder.withCursorText(cursorText) }
            if let selection = theme.selectionBackground { builder.withSelectionBackground(selection) }
            if let selection = theme.selectionForeground { builder.withSelectionForeground(selection) }
            for (index, color) in theme.colors.palette.sorted(by: { $0.key < $1.key }) {
                builder.withPalette(index, color: color)
            }
        }
        return TerminalTheme(light: colors, dark: colors)
    }

    private func apply(_ look: TerminalLook, after previous: TerminalLook) {
        if look.fontFamilies != previous.fontFamilies {
            controller.setTerminalConfiguration(Self.fontConfiguration(look))
        }
        if look.colors != previous.colors { showColors() }
        if look.fontSize != previous.fontSize { showFontSize() }
    }

    /// Brings the surface to the look's size: through the `set_font_size` binding action, which
    /// resizes the live surface (its grid change is reported, debounced, as one resize); without a
    /// surface yet, as the size the surface will start at.
    private func showFontSize() {
        let wanted = Self.ghosttySize(Self.look.fontSize)
        guard let current = view.fontSize else {
            var options = view.configuration
            guard options.fontSize != wanted else { return }
            options.fontSize = wanted
            view.configuration = options
            return
        }
        guard abs(current - wanted) > 0.01 else { return }
        view.performBindingAction("set_font_size:\(wanted)")
    }
}

extension GhosttyBridge: TerminalSurfaceFontSizeDelegate, TerminalSurfaceLifecycleDelegate {
    /// Other than ours, the only change to a live surface's size is a hardware keyboard's ⌘= / ⌘-
    /// / ⌘0 (the library's own pinch is taken over by `PinchZoom`): it becomes the size of every
    /// terminal, rounded to whole points within the setting's range; one already at a limit springs
    /// back.
    func terminalDidChangeFontSize(_ fontSize: Float) {
        guard !surfaceFresh, abs(fontSize - Self.ghosttySize(Self.look.fontSize)) > 0.01 else { return }
        let chosen = AppearanceSettings.clamped(Self.points(fontSize))
        // After the library's own bookkeeping of this change has finished.
        Task { @MainActor [weak self] in
            if chosen != Self.look.fontSize, let onFontSizeChosen = Self.onFontSizeChosen {
                onFontSizeChosen(chosen)
            } else {
                self?.showFontSize()
            }
        }
    }

    /// A new surface starts at the size it was built with: the look's, unless it changed meanwhile.
    func terminalDidAttachSurface(_ surface: GhosttyTerminal.TerminalSurface) {
        surfaceFresh = false
        #if DEBUG
            debugSurface = surface
        #endif
        showFontSize()
    }

    func terminalDidDetachSurface() {
        surfaceFresh = true
        #if DEBUG
            debugSurface = nil
        #endif
    }
}

#if DEBUG
    extension GhosttyBridge {
        /// `TRIKE_DEBUG_CLIPBOARD=paste`: `text` pasted through paste protection, as the key bar's
        /// Paste pastes the clipboard (the simulator's clipboard would raise the system's Allow
        /// Paste prompt first, which cannot be tapped in the check).
        func debugPasteWithProtection(_ text: String) {
            _ = debugSurface?.pasteWithProtection(text: text)
        }
    }
#endif

extension GhosttyBridge: TerminalSurfaceOpenURLDelegate {
    /// Every link is the page's (Ghostty is told it was handled): tapping one never opens it
    /// directly, it shows the link sheet.
    func terminalDidRequestOpenURL(_ url: String, kind: TerminalOpenURLKind) {
        // Per the library: `.unknown` is a URL detected in the text, `.osc8` a hyperlink, and
        // `.text` / `.html` files Ghostty writes itself.
        let linkKind: TerminalLinkKind
        switch kind {
        case .osc8: linkKind = .hyperlink
        case .unknown: linkKind = .detected
        case .text, .html: linkKind = .ghosttyFile
        }
        onOpenURL?(url, linkKind)
    }
}

/// A clipboard decision left to the user: a program's OSC 52 read, or a paste that Ghostty's paste
/// protection held back (line breaks or control characters while the program has no bracketed
/// paste). Settled once with `answer(_:)`; the page decides (`ClipboardQuestions`).
@MainActor
final class ClipboardQuestion {
    let kind: ClipboardRequestKind
    private var completion: ((ClipboardAnswer) -> Void)?

    fileprivate init(kind: ClipboardRequestKind, completion: @escaping (ClipboardAnswer) -> Void) {
        self.kind = kind
        self.completion = completion
    }

    func answer(_ answer: ClipboardAnswer) {
        guard let completion else { return }
        self.completion = nil
        completion(answer)
    }
}

extension GhosttyBridge: TerminalSurfaceClipboardConfirmationDelegate {
    /// A held-back paste goes to the page (`onClipboardQuestion`); dropped unanswered, the library
    /// refuses it. A write is allowed (with `clipboard-write = allow` Ghostty does not ask about
    /// one); a read is refused (with `clipboard-read = deny` none comes: reads are the bridge's,
    /// `askClipboardRead`).
    func terminalDidRequestClipboardConfirmation(_ request: TerminalClipboardConfirmationRequest) {
        switch request.kind {
        case .osc52Write:
            request.respond(allow: true)
        case .osc52Read:
            request.respond(allow: false)
        case .paste:
            guard let onClipboardQuestion else {
                request.respond(allow: true)  // no one to ask: the user's paste goes ahead
                return
            }
            onClipboardQuestion(ClipboardQuestion(kind: .paste) { answer in request.respond(allow: answer == .allow) })
        }
    }

    /// A program's OSC 52 read: the page asks; the clipboard is read only once the user allowed
    /// it (iOS may then ask to Allow Paste as well), and the program gets its text. Refused, or
    /// nobody to ask: an empty answer, so it does not wait for one. Allowed too late: nothing
    /// (`ClipboardAnswer.drop`).
    fileprivate func askClipboardRead(selection: String) {
        let sink = inputSink
        let settle = { (answer: ClipboardAnswer) in
            switch answer {
            case .allow:
                sink.yield(ClipboardReadScanner.answer(selection: selection, text: UIPasteboard.general.string))
            case .refuse:
                sink.yield(ClipboardReadScanner.answer(selection: selection, text: nil))
            case .drop:
                break
            }
        }
        guard let onClipboardQuestion else { return settle(.refuse) }
        onClipboardQuestion(ClipboardQuestion(kind: .read, completion: settle))
    }
}

/// Tells the main queue that the user's input reached the terminal (`GhosttyBridge.onInput`).
/// The terminal's write callback runs on Ghostty's IO thread, once per key or event; one hop is
/// queued at a time. The terminal's automatic replies (DA, CPR, DECRPM, OSC 10/11/4, OSC 52) and
/// focus reports (`CSI I` / `CSI O`, sent when an alert takes the keyboard and gives it back) are
/// not the user's input (`isUserInput`): they must not lift a refused pane's clipboard lockout.
private final class InputTap: @unchecked Sendable {
    /// Read and written on the main queue only.
    nonisolated(unsafe) var handler: (() -> Void)?
    private let lock = NSLock()
    private var queued = false

    func fire(_ data: Data) {
        guard isUserInput([UInt8](data)) else { return }
        let first = lock.withLock {
            defer { queued = true }
            return !queued
        }
        guard first else { return }
        DispatchQueue.main.async {
            self.lock.withLock { self.queued = false }
            self.handler?()
        }
    }
}

extension UIColor {
    fileprivate convenience init(_ color: TerminalColor) {
        self.init(
            red: CGFloat(color.red) / 255, green: CGFloat(color.green) / 255, blue: CGFloat(color.blue) / 255, alpha: 1)
    }
}

extension GhosttyBridge: TerminalSurfaceGridResizeDelegate {
    func terminalDidResize(_ size: TerminalGridMetrics) {
        let scale = view.window?.screen.nativeScale ?? view.traitCollection.displayScale
        if scale > 0, size.cellWidthPixels > 0, size.cellHeightPixels > 0 {
            let cell = CGSize(
                width: CGFloat(size.cellWidthPixels) / scale, height: CGFloat(size.cellHeightPixels) / scale)
            if cell != cellSize { cellSize = cell }
            Self.lastCellSize = cell
            if size.columns > 0, size.rows > 0 { grid = (Int(size.columns), Int(size.rows)) }
        }
        sizeSink.yield(
            GridSize(
                columns: Int(size.columns), rows: Int(size.rows), cellWidthPx: Int(size.cellWidthPixels),
                cellHeightPx: Int(size.cellHeightPixels)))
    }
}

/// A direction between panes (⌘⌥ + arrow).
enum PaneDirection {
    case left, right, up, down
}

/// An app shortcut the terminal hands on instead of typing it (⌘ + a key, or ⌘⇧ + a key, nothing
/// else held): ⌘K the command palette, ⌘T a new tab, ⌘W close the focused pane (the tab when it
/// has one pane), ⌘⇧W close the tab, ⌘D / ⌘⇧D split the focused pane right / down (as Ghostty
/// does), ⌘[ / ⌘] the previous / next tab, ⌘1…⌘9 the nth tab. The page's SwiftUI shortcuts list
/// them in the ⌘-hold overlay; the page decides whether one applies (`TrikeTerminalView.onAppKey`).
enum AppKey: Equatable {
    case palette, newTab, closePane, closeTab, splitRight, splitDown, previousTab, nextTab
    /// 1…9.
    case tab(Int)

    @MainActor init?(_ press: UIPress) {
        guard let key = press.key else { return nil }
        let flags = key.modifierFlags.intersection([.command, .alternate, .control, .shift])
        let shift: Bool
        switch flags {
        case .command: shift = false
        case [.command, .shift]: shift = true
        default: return nil
        }
        let byCharacter = shift ? Self.shiftedByCharacter : Self.byCharacter
        let byKeyCode = shift ? Self.shiftedByKeyCode : Self.byKeyCode
        // The key's character on the current layout, as SwiftUI's shortcuts match it. Else by
        // the key's place: on a layout whose characters are not ASCII (Chinese pinyin types "】"
        // for "]") any of the keys; on any other only the digit row (AZERTY types "&" for 1).
        let characters = key.charactersIgnoringModifiers.lowercased()
        if let match = byCharacter[characters] {
            self = match
        } else if !characters.unicodeScalars.allSatisfy(\.isASCII), let match = byKeyCode[key.keyCode] {
            self = match
        } else if let match = byKeyCode[key.keyCode], case .tab = match {
            self = match
        } else {
            return nil
        }
    }

    private static let byCharacter: [String: AppKey] = [
        "k": .palette, "t": .newTab, "w": .closePane, "d": .splitRight, "[": .previousTab, "]": .nextTab,
        "1": .tab(1), "2": .tab(2), "3": .tab(3), "4": .tab(4), "5": .tab(5), "6": .tab(6), "7": .tab(7),
        "8": .tab(8), "9": .tab(9),
    ]

    private static let byKeyCode: [UIKeyboardHIDUsage: AppKey] = [
        .keyboardK: .palette, .keyboardT: .newTab, .keyboardW: .closePane, .keyboardD: .splitRight,
        .keyboardOpenBracket: .previousTab, .keyboardCloseBracket: .nextTab, .keyboard1: .tab(1),
        .keyboard2: .tab(2), .keyboard3: .tab(3), .keyboard4: .tab(4), .keyboard5: .tab(5), .keyboard6: .tab(6),
        .keyboard7: .tab(7), .keyboard8: .tab(8), .keyboard9: .tab(9),
    ]

    /// With ⇧ held.
    private static let shiftedByCharacter: [String: AppKey] = ["w": .closeTab, "d": .splitDown]

    private static let shiftedByKeyCode: [UIKeyboardHIDUsage: AppKey] = [
        .keyboardW: .closeTab, .keyboardD: .splitDown,
    ]
}

/// `UITerminalView` with the app's own key bar (`KeyBar`) as its accessory, and the routing of
/// hardware keys between the terminal, the page and other text inputs.
final class TrikeTerminalView: UITerminalView {
    /// The key bar's ✎: opens the compose box.
    var onToggleCompose: (() -> Void)?
    /// The key bar's attach key; nil hides the key.
    var onAttach: (() -> Void)? {
        didSet { if (oldValue == nil) != (onAttach == nil) { keyBar?.rebuild() } }
    }
    /// The key bar's (and the ⋯ menu's) paste while the clipboard has an image and no text
    /// (`Attachments.pasteUploadsImage`): the page uploads it instead.
    var onPasteImage: (() -> Void)?
    /// The pane's program works or waits for the user: the key bar's C-c turns red. Set by the page.
    var interruptible = false {
        didSet { keyBar?.interruptible = interruptible }
    }
    /// Bytes for the shell when a key cannot go through libghostty (no surface yet).
    var sendBytes: (([UInt8]) -> Void)?
    /// A touch began on the terminal, or it became first responder.
    var onActivate: (() -> Void)?
    /// The horizontal swipe between panes (single-pane mode).
    let paneSwipe = PaneSwipe()
    /// The two-finger pinch, reported to the page instead of zooming this terminal alone.
    let pinchZoom = PinchZoom()

    override init(frame: CGRect) {
        super.init(frame: frame)
        paneSwipe.install(on: self)
        pinchZoom.install(on: self)
        // Ctrl and Alt are libghostty's sticky modifiers (its typing paths apply them); the bar
        // mirrors them.
        setStickyModifierChangeHandler { [weak self] in self?.keyBar?.refreshKeys() }
        // The bar floats on the terminal's paper: light or dark as the page's controls are (the
        // page sets the style from the paper's luminance).
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: TrikeTerminalView, _) in
            self.keyBar?.overrideUserInterfaceStyle = self.traitCollection.userInterfaceStyle
        }
        let center = NotificationCenter.default
        for name in [Notification.Name.GCKeyboardDidConnect, .GCKeyboardDidDisconnect] {
            center.addObserver(self, selector: #selector(hardwareKeyboardChanged), name: name, object: nil)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @discardableResult
    override func becomeFirstResponder() -> Bool {
        let result = super.becomeFirstResponder()
        if result { onActivate?() }
        return result
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        onActivate?()
        super.touchesBegan(touches, with: event)
    }

    /// The first attach to a window has happened (the hardware-keyboard focus is tried once).
    private var attachedOnce = false

    /// Made the first time the software keyboard comes up.
    private var keyBar: KeyBar?
    /// Shift, sticky like Ctrl and Alt (libghostty's sticky modifiers have no Shift).
    private var shift = StickyModifier()

    /// The key bar over the software keyboard; none with a hardware keyboard, which has the keys.
    override var inputAccessoryView: UIView? {
        guard !Self.hardwareKeyboardAttached else { return nil }
        if let keyBar { return keyBar }
        let bar = KeyBar(host: self)
        bar.interruptible = interruptible
        bar.overrideUserInterfaceStyle = traitCollection.userInterfaceStyle
        keyBar = bar
        return bar
    }

    /// A keyboard was connected or disconnected: the accessory comes or goes with it. A connected
    /// one has real modifiers: sticky ones left armed or locked on the bar (now gone) are released.
    @objc nonisolated private func hardwareKeyboardChanged() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if Self.hardwareKeyboardAttached {
                shift.reset()
                resetStickyModifiers()
                keyBar?.refreshKeys()
            }
            if isFirstResponder { reloadInputViews() }
        }
    }

    /// Take the keyboard on the first attach to a window: the page sets it for the pane that has
    /// its focus when a hardware keyboard is attached (nothing else would take the keys) or the
    /// keyboard was up on the pane shown before (a pane switch keeps typing in place).
    var focusOnAttach = false

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil, !attachedOnce else { return }
        attachedOnce = true
        guard focusOnAttach else { return }
        // Not inside SwiftUI's update pass that attached the view.
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.keysBelongElsewhere else { return }
            self.acquireProgrammaticFocus()
        }
    }

    /// A plain tap toggles the software keyboard by resigning first responder; with a hardware
    /// keyboard that would leave nothing to take its keys, so a tap keeps the focus then (the
    /// accessory bar stays up). Taking focus (not first responder yet) works as before.
    ///
    /// The library calls this only for a plain tap that it has already clicked into the terminal:
    /// one finger, short, within its slop, no selection or edit menu to dismiss, not a tap that
    /// stopped a scroll, not on an http(s) link (which opened instead); a pinch, a scroll or the
    /// pane swipe makes its tap recognizer fail. So that is where a tap is reported
    /// (`onPlainTap`), before the toggle and without holding it up.
    override func toggleSoftwareKeyboard() {
        if let point = plainTapPoint { onPlainTap?(point) }
        if isFirstResponder, Self.hardwareKeyboardAttached { return }
        super.toggleSoftwareKeyboard()
    }

    /// A plain tap at a point in the view (`toggleSoftwareKeyboard`): the bridge looks for a path
    /// there.
    var onPlainTap: ((CGPoint) -> Void)?

    /// Where the finger lifted, while `touchesEnded` runs (the tap path without inline selection).
    private var touchEndPoint: CGPoint?

    /// The tap behind the current `toggleSoftwareKeyboard`: the library's single-tap recognizer
    /// as it fires (inline selection, the default), else the touch that just ended; nil for a call
    /// from anywhere else.
    private var plainTapPoint: CGPoint? {
        let tap = gestureRecognizers?.first { recognizer in
            guard let tap = recognizer as? UITapGestureRecognizer else { return false }
            return tap.numberOfTapsRequired == 1 && tap.state == .ended
        }
        return tap?.location(in: self) ?? touchEndPoint
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        touchEndPoint = touches.count == 1 ? touches.first?.location(in: self) : nil
        defer { touchEndPoint = nil }
        super.touchesEnded(touches, with: event)
    }

    // The software keyboard's typing: libghostty applies sticky Ctrl / Alt itself; Shift is ours.

    override func insertText(_ text: String) {
        guard shift.isActive, markedTextRange == nil else {
            super.insertText(text)
            return
        }
        _ = shift.consume()
        keyBar?.refreshKeys()
        if text == "\n" || text == "\r" {
            // Shift-Return (a new line in Claude Code and others on the kitty protocol).
            sendKey(.enter, modifiers: .shift)
        } else {
            super.insertText(text.count == 1 ? text.uppercased() : text)
        }
    }

    override func deleteBackward() {
        if shift.isActive, markedTextRange == nil {
            _ = shift.consume()
            keyBar?.refreshKeys()
        }
        super.deleteBackward()
    }

    static var hardwareKeyboardAttached: Bool {
        #if DEBUG
            // TRIKE_DEBUG_KEYBOARD: the simulator always reports a keyboard; act as if none.
            if DebugLaunch.current.keyboard || DebugLaunch.current.noKeyboard { return false }
        #endif
        return GCKeyboard.coalesced != nil
    }

    // Hardware keys go to whatever text input is first responder. The library handles any press
    // that reaches `pressesBegan` (an arrow goes straight to the shell; letters under a composing
    // IME are loaned to the input method, so they still landed in the right place), and with
    // another text input focused (the compose box, the rename alert's field, the settings sheet)
    // presses still arrived here: inside the SwiftUI host, SwiftUI's key-press responder forwards
    // presses to platform views off the first responder's chain. So the box's arrows (and an
    // alert's Return) went to the shell. Then a press goes where the library sends the ones it
    // declines: the text input system at `UIApplication`, which serves the real first responder.
    // (Never `next` here: inside the SwiftUI host that walk can loop back to this view.) With this
    // view focused, or no text input focused at all, the library handles it as before.

    /// Presses handed to the library: their changes and ends go to it too, as it keeps per-press
    /// state, even if focus has moved since.
    private var ownPresses: Set<UIPress> = []

    /// Another text input is first responder: keys are its own. Only a responder that takes text
    /// (`UIKeyInput`) counts: one that does not (a SwiftUI host keeping focus for its shortcuts)
    /// would drop the typing that the terminal can take.
    private var keysBelongElsewhere: Bool {
        guard !isFirstResponder, let responder = UIResponder.currentFirstResponder else { return false }
        return responder !== self && responder is UIKeyInput
    }

    override var keyCommands: [UIKeyCommand]? {
        guard !keysBelongElsewhere else { return nil }
        guard onPaneKey != nil, claimsPaneKeys else { return super.keyCommands }
        return (super.keyCommands ?? []) + Self.paneKeyCommands
    }

    /// ⌘⌥ + an arrow: move the page's focus to another pane. Nil, or `claimsPaneKeys` off (a tab
    /// with one pane): the keys go to the terminal.
    var onPaneKey: ((PaneDirection) -> Void)?
    var claimsPaneKeys = false

    /// Claimed ahead of the text input system, which takes arrows (with any modifiers) for itself,
    /// so a SwiftUI shortcut on the page never sees them while the terminal has the keyboard. Also
    /// listed in the ⌘-hold overlay.
    private static let paneKeyCommands: [UIKeyCommand] = [
        (UIKeyCommand.inputLeftArrow, String(localized: "Pane Left")),
        (UIKeyCommand.inputRightArrow, String(localized: "Pane Right")),
        (UIKeyCommand.inputUpArrow, String(localized: "Pane Above")),
        (UIKeyCommand.inputDownArrow, String(localized: "Pane Below")),
    ].map { input, title in
        let command = UIKeyCommand(
            title: title, action: #selector(handlePaneKey(_:)), input: input, modifierFlags: [.command, .alternate])
        command.wantsPriorityOverSystemBehavior = true
        return command
    }

    @objc private func handlePaneKey(_ command: UIKeyCommand) {
        let direction: PaneDirection? =
            switch command.input {
            case UIKeyCommand.inputLeftArrow: .left
            case UIKeyCommand.inputRightArrow: .right
            case UIKeyCommand.inputUpArrow: .up
            case UIKeyCommand.inputDownArrow: .down
            default: nil
            }
        if let direction { onPaneKey?(direction) }
    }

    /// An app shortcut was pressed while the terminal has the keyboard: true if the page acted on
    /// it (the press is then not typed); false, or nil, types it (⌘W with nothing to close).
    var onAppKey: ((AppKey) -> Bool)?

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if keysBelongElsewhere {
            UIApplication.shared.pressesBegan(presses, with: event)
            return
        }
        // The key commands above do not match on the device's text input path (seen in the
        // simulator: the press arrives here instead), so ⌘⌥ + arrow is caught here too.
        if onPaneKey != nil, claimsPaneKeys, presses.count == 1, let direction = presses.first.flatMap(Self.paneDirection) {
            paneKeyPresses.formUnion(presses)
            onPaneKey?(direction)
            return
        }
        // Likewise the page's SwiftUI shortcuts never see a ⌘ key while the terminal takes it.
        if presses.count == 1, let key = presses.first.flatMap(AppKey.init), onAppKey?(key) == true {
            paneKeyPresses.formUnion(presses)
            return
        }
        ownPresses.formUnion(presses)
        super.pressesBegan(presses, with: event)
    }

    /// ⌘⌥ + arrow presses taken for `onPaneKey`, and ⌘ shortcuts taken for `onAppKey`: their
    /// changes and ends go nowhere.
    private var paneKeyPresses: Set<UIPress> = []

    private static func paneDirection(_ press: UIPress) -> PaneDirection? {
        guard let key = press.key else { return nil }
        let flags = key.modifierFlags.intersection([.command, .alternate, .control, .shift])
        guard flags == [.command, .alternate] else { return nil }
        return switch key.keyCode {
        case .keyboardLeftArrow: .left
        case .keyboardRightArrow: .right
        case .keyboardUpArrow: .up
        case .keyboardDownArrow: .down
        default: nil
        }
    }

    override func pressesChanged(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let presses = presses.subtracting(paneKeyPresses)
        let (own, other) = split(presses)
        if !own.isEmpty { super.pressesChanged(own, with: event) }
        if !other.isEmpty { UIApplication.shared.pressesChanged(other, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let presses = takePaneKeyPresses(from: presses)
        let (own, other) = split(presses)
        ownPresses.subtract(own)
        if !own.isEmpty { super.pressesEnded(own, with: event) }
        if !other.isEmpty { UIApplication.shared.pressesEnded(other, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let presses = takePaneKeyPresses(from: presses)
        let (own, other) = split(presses)
        ownPresses.subtract(own)
        if !own.isEmpty { super.pressesCancelled(own, with: event) }
        if !other.isEmpty { UIApplication.shared.pressesCancelled(other, with: event) }
    }

    /// `presses` without the ones taken for the page, which are forgotten.
    private func takePaneKeyPresses(from presses: Set<UIPress>) -> Set<UIPress> {
        let taken = presses.intersection(paneKeyPresses)
        paneKeyPresses.subtract(taken)
        return presses.subtracting(taken)
    }

    private func split(_ presses: Set<UIPress>) -> (own: Set<UIPress>, other: Set<UIPress>) {
        (presses.intersection(ownPresses), presses.subtracting(ownPresses))
    }
}

/// A one-finger horizontal pan over the terminal that reports a swipe to the next or previous pane.
/// It recognizes alongside the terminal's own gestures (scrolling, selection); it does not begin
/// for a mostly vertical move, on a text selection, at the screen's leading edge (the back swipe)
/// or while nobody listens.
final class PaneSwipe: NSObject, UIGestureRecognizerDelegate {
    var onSwipe: ((Int) -> Void)?
    /// How far the finger has to travel, in points.
    static let distance: CGFloat = 30
    /// The band at the window's leading edge left to the system's back swipe.
    static let edge: CGFloat = 24
    private weak var view: UITerminalView?
    private let recognizer = UIPanGestureRecognizer()

    func install(on view: UITerminalView) {
        self.view = view
        recognizer.addTarget(self, action: #selector(pan(_:)))
        recognizer.maximumNumberOfTouches = 1
        recognizer.cancelsTouchesInView = false
        recognizer.delegate = self
        view.addGestureRecognizer(recognizer)
    }

    @objc private func pan(_ recognizer: UIPanGestureRecognizer) {
        guard recognizer.state == .ended, let view else { return }
        let moved = recognizer.translation(in: view)
        guard abs(moved.x) >= Self.distance, abs(moved.x) > abs(moved.y) * 1.5 else { return }
        onSwipe?(moved.x < 0 ? 1 : -1)
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard onSwipe != nil, let view, let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
        let velocity = pan.velocity(in: view)
        guard abs(velocity.x) > abs(velocity.y) * 1.5 else { return false }
        if view.selectionRegion != nil { return false }
        if let window = view.window {
            // The leading edge: the left one, the right one in a right-to-left layout.
            let start = pan.location(in: window).x - pan.translation(in: window).x
            let fromLeading =
                view.effectiveUserInterfaceLayoutDirection == .rightToLeft ? window.bounds.width - start : start
            if fromLeading < Self.edge { return false }
        }
        return true
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool { true }
}

/// The terminal's two-finger pinch, for the page. libghostty's `UITerminalView` has a pinch
/// recognizer of its own that zooms that one terminal a step at a time, each step a resize; this
/// takes the recognizer over (same recognizer, so it meets the view's scrolling, selection and
/// pane-swipe gestures exactly as before) and reports the pinch's scale instead. The page shows the
/// size while the fingers move and sets it for every pane when they lift.
@MainActor
final class PinchZoom: NSObject {
    enum Phase {
        /// The pinch's scale since it began.
        case changed(scale: CGFloat)
        case ended
        case cancelled
    }

    var onPinch: ((Phase) -> Void)?
    private weak var view: UIView?

    /// libghostty's own pinch action (internal to the library, so reached by its selector). Its
    /// start-of-pinch work is still wanted: it stops a momentum scroll, dismisses a touch
    /// selection and disarms the tap that would toggle the keyboard.
    private static let libraryAction = NSSelectorFromString("handlePinchGesture:")

    func install(on view: UIView) {
        guard let pinch = view.gestureRecognizers?.first(where: { $0 is UIPinchGestureRecognizer }) else {
            assertionFailure("libghostty's terminal view has no pinch recognizer to take over")
            return
        }
        self.view = view
        pinch.removeTarget(nil, action: nil)
        pinch.addTarget(self, action: #selector(handle(_:)))
    }

    @objc private func handle(_ pinch: UIPinchGestureRecognizer) {
        if pinch.state == .began, let view, view.responds(to: Self.libraryAction) {
            // Only `.began`: the library's `.changed` would zoom this terminal by itself, and its
            // `.ended` only resets the step count that `.began` sets again.
            view.perform(Self.libraryAction, with: pinch)
        }
        switch pinch.state {
        case .began, .changed: onPinch?(.changed(scale: pinch.scale))
        case .ended: onPinch?(.ended)
        case .cancelled, .failed: onPinch?(.cancelled)
        default: break
        }
    }
}

extension UIResponder {
    private static weak var captured: UIResponder?

    /// The app's first responder, if any: a nil-targeted action goes to it first. Something up
    /// the chain (the window) answers when there is none, so only a real first responder counts.
    static var currentFirstResponder: UIResponder? {
        captured = nil
        UIApplication.shared.sendAction(#selector(trikeCaptureFirstResponder), to: nil, from: nil, for: nil)
        defer { captured = nil }
        guard let responder = captured, responder.isFirstResponder else { return nil }
        return responder
    }

    @objc private func trikeCaptureFirstResponder() {
        UIResponder.captured = self
    }
}

// MARK: - The key bar's keys

extension TrikeTerminalView: KeyBarHost {
    func keyBarActivation(_ modifier: BarKey) -> StickyModifier.Activation {
        switch modifier {
        case .ctrl: Self.activation(stickyActivation(for: .ctrl))
        case .alt: Self.activation(stickyActivation(for: .alt))
        case .shift: shift.activation
        default: .off
        }
    }

    func keyBarToggle(_ modifier: BarKey) {
        switch modifier {
        case .ctrl: toggleStickyModifier(.ctrl)
        case .alt: toggleStickyModifier(.alt)
        case .shift:
            shift.tap(at: Date())
            keyBar?.refreshKeys()
        default: break
        }
    }

    /// Keys go through libghostty's key path (`sendKey`), as a hardware key would, so the
    /// terminal's modes decide the bytes (application cursor keys, the kitty keyboard protocol).
    /// On a new press libghostty adds its sticky Ctrl / Alt itself and spends an armed one; Shift
    /// is spent here. A repeat names the modifiers of its first press.
    @discardableResult
    func keyBarSend(_ key: BarKey, held: KeyModifiers?) -> KeyModifiers {
        let taken: KeyModifiers
        if let held {
            taken = held
        } else {
            var now: KeyModifiers = []
            if stickyActivation(for: .ctrl) != .inactive { now.insert(.ctrl) }
            if stickyActivation(for: .alt) != .inactive { now.insert(.alt) }
            if shift.consume() {
                now.insert(.shift)
                keyBar?.refreshKeys()
            }
            taken = now
        }
        type(key, modifiers: held ?? taken.intersection(.shift), all: taken)
        return taken
    }

    var keyBarCanAttach: Bool { onAttach != nil }

    /// The view's own paste (as its edit menu does, and the ⋯ menu's Paste): Ghostty's paste
    /// binding, with bracketed paste and paste protection. iOS may ask to Allow Paste. An image
    /// without text on the clipboard is uploaded instead (`onPasteImage`).
    func keyBarPaste() {
        if let onPasteImage, Attachments.pasteUploadsImage {
            onPasteImage()
        } else {
            paste(nil)
        }
    }

    func keyBarAttach() { onAttach?() }

    func keyBarCompose() { onToggleCompose?() }

    func keyBarHideKeyboard() { _ = resignFirstResponder() }

    /// Sends `key` with `modifiers` named on the press (`all`: every modifier it carries, for the
    /// byte fallback). A chord adds its own.
    private func type(_ key: BarKey, modifiers: KeyModifiers, all: KeyModifiers) {
        var key = key
        var modifiers = modifiers
        var all = all
        if case .chord(let chord) = key {
            modifiers.formUnion(chord.modifiers)
            all.formUnion(chord.modifiers)
            key = chord.key
        }
        let flags = Self.ghosttyModifiers(modifiers)
        let sent: Bool
        switch key {
        case .text(let text):
            for character in text {
                if let press = TerminalKeyPress(typing: character, modifiers: flags) {
                    if !sendKey(press) { sendFallback(.text(String(character)), all) }
                } else {
                    // Not on a US key (é, 中): typed as the software keyboard types it.
                    super.insertText(all.contains(.shift) ? character.uppercased() : String(character))
                }
            }
            return
        default:
            guard let terminalKey = Self.terminalKey(key) else { return }
            sent = sendKey(TerminalKeyPress(terminalKey, modifiers: flags))
        }
        if !sent { sendFallback(key, all) }
    }

    private func sendFallback(_ key: BarKey, _ modifiers: KeyModifiers) {
        guard
            let bytes = KeyEncoding.bytes(
                for: key, ctrl: modifiers.contains(.ctrl), alt: modifiers.contains(.alt),
                shift: modifiers.contains(.shift))
        else { return }
        sendBytes?(bytes)
        // libghostty never saw the key, so an armed Ctrl or Alt it holds was not spent: it would
        // apply to the next key too. Spend it (this also releases a lock, the lesser surprise).
        if stickyActivation(for: .ctrl) == .armed || stickyActivation(for: .alt) == .armed {
            resetStickyModifiers()
        }
    }

    private static func terminalKey(_ key: BarKey) -> TerminalKey? {
        switch key {
        case .esc: .escape
        case .tab: .tab
        case .enter: .enter
        case .backspace: .backspace
        case .up: .arrowUp
        case .down: .arrowDown
        case .left: .arrowLeft
        case .right: .arrowRight
        case .home: .home
        case .end: .end
        case .pageUp: .pageUp
        case .pageDown: .pageDown
        case .function(let number):
            [.f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12][safe: number - 1]
        default: nil
        }
    }

    private static func ghosttyModifiers(_ modifiers: KeyModifiers) -> TerminalInputModifiers {
        var flags: TerminalInputModifiers = []
        if modifiers.contains(.ctrl) { flags.insert(.ctrl) }
        if modifiers.contains(.alt) { flags.insert(.alt) }
        if modifiers.contains(.shift) { flags.insert(.shift) }
        return flags
    }

    private static func activation(_ activation: TerminalPublicStickyActivation) -> StickyModifier.Activation {
        switch activation {
        case .inactive: .off
        case .armed: .armed
        case .locked: .locked
        }
    }
}

extension Array {
    fileprivate subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
