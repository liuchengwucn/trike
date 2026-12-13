import Foundation
import Observation
import Synchronization
import TrikeClient

/// The panes of one window that the phone shows: one BlockSession per shown pane. Opens the panes
/// the mode shows, gives back the ones it stops showing, and parks / resumes them together.
///
/// The per-block behaviour (give-back registry, grace period, frozen screen, take-over) stays
/// inside each `BlockSession`. A pane hidden by a mode change is closed in the background; showing
/// it again soon after makes a new `BlockSession`, which waits for that give-back before taking the
/// block (`GiveBacks`).
@MainActor
@Observable
public final class WindowSession {
    public typealias RendererFactory = @MainActor (String) -> any TerminalRenderer  // blockID → renderer
    typealias SessionFactory = @MainActor (_ blockID: String, _ renderer: any TerminalRenderer) -> BlockSession

    public let sessionID: String
    public private(set) var windowID: String
    public private(set) var mode: PaneMode = .none
    /// Shown panes only.
    public private(set) var panes: [String: BlockSession] = [:]
    /// The pane keyboard input goes to (local only; never sent to Rex).
    public var focusedPane: String?
    /// Called with each pane's new `BlockSession` right after it is made, before it opens (the app
    /// gives it its theme settings).
    @ObservationIgnored public var onPaneCreated: (@MainActor (BlockSession) -> Void)?
    /// Panes given back on purpose before their block closes (`release(blockID:)`): left out of
    /// every layout applied until one no longer has them, or `readmit(blockID:)`.
    public private(set) var released: Set<String> = []
    /// The layout last applied (`readmit` applies it again; `release` picks a neighbour in it).
    @ObservationIgnored private var lastLayout: WindowLayout?

    /// Where the window is in the app's lifecycle: panes shown while parked or suspended are made
    /// but not opened until `unpark()` / `reconnect()` (opening takes the block, which must not
    /// happen in the background).
    private enum Phase { case active, parked, suspended, closed }
    @ObservationIgnored private var phase = Phase.active
    /// Closes of panes no longer shown, still in flight; `close()` waits for them too.
    @ObservationIgnored private var closing: [Int: Task<Void, Never>] = [:]
    @ObservationIgnored private var closings = 0
    /// The work of the first `close()`; later calls wait for it.
    @ObservationIgnored private var closeTask: Task<Void, Never>?
    @ObservationIgnored private let makeRenderer: RendererFactory
    @ObservationIgnored private let makeSession: SessionFactory

    public convenience init(
        sessionID: String, windowID: String, controls: any ControlConnecting, data: any DataConnecting,
        makeRenderer: @escaping RendererFactory
    ) {
        self.init(sessionID: sessionID, windowID: windowID, makeRenderer: makeRenderer) { blockID, renderer in
            BlockSession(sessionID: sessionID, blockID: blockID, controls: controls, data: data, renderer: renderer)
        }
    }

    /// With the way a pane's `BlockSession` is made given (tests: their own give-back registry and
    /// retry delays).
    init(
        sessionID: String, windowID: String, makeRenderer: @escaping RendererFactory,
        makeSession: @escaping SessionFactory
    ) {
        self.sessionID = sessionID
        self.windowID = windowID
        self.makeRenderer = makeRenderer
        self.makeSession = makeSession
    }

    /// Applies a layout and mode: opens newly shown panes, closes (gives back) panes no longer shown.
    /// `.whole` shows every tiled pane, `.single(id)` only `id` (which may be a floating pane),
    /// `.none` nothing.
    public func apply(layout: WindowLayout, mode: PaneMode) {
        guard phase != .closed else { return }
        if mode != self.mode {
            TrikeLog.log("window", "\(TrikeLog.short(windowID)) mode \(Self.logName(mode)), \(layout.tiledBlockIDs.count) tiled panes")
        }
        self.mode = mode
        lastLayout = layout
        let inLayout = Set(layout.tiledBlockIDs + layout.floatingBlockIDs)
        if !released.isSubset(of: inLayout) { released.formIntersection(inLayout) }
        var shown: [String]
        switch mode {
        case .whole: shown = layout.tiledBlockIDs
        case .single(let blockID): shown = [blockID]
        case .none: shown = []
        }
        shown.removeAll { released.contains($0) }
        let shownSet = Set(shown)

        var next: [String: BlockSession] = [:]
        var added: [BlockSession] = []
        for blockID in shown where next[blockID] == nil {
            if let pane = panes[blockID] {
                next[blockID] = pane
            } else {
                let pane = makeSession(blockID, makeRenderer(blockID))
                onPaneCreated?(pane)
                next[blockID] = pane
                added.append(pane)
            }
        }
        let hidden = panes.filter { !shownSet.contains($0.key) }.map(\.value)
        panes = next
        // The hidden panes' closes are started first: each registers its give-back in `GiveBacks` in
        // its first step (before any await), and its task runs before the attempt task of a pane
        // shown again here, so the new session's take waits for that give-back.
        for pane in hidden { closeInBackground(pane) }
        if phase == .active {
            for pane in added { pane.open() }
        }
        // The first shown pane in reading order (tiled layout order).
        if focusedPane.map({ !shownSet.contains($0) }) ?? true { focusedPane = shown.first }
    }

    /// A mode for a log line: the kind, and a single pane's short ID.
    static func logName(_ mode: PaneMode) -> String {
        switch mode {
        case .whole: "whole window"
        case .single(let blockID): "single pane \(TrikeLog.short(blockID))"
        case .none: "none"
        }
    }

    /// Gives one shown pane back before its block is closed (as leaving the page does: the
    /// size recorded for an undo is then the Mac's): the pane leaves `panes` and every layout
    /// applied while it is still in it. The focus moves to its neighbour in the layout order (next,
    /// else previous): a single-pane page then shows that one once it applies its mode again.
    /// Returns once the give-back is done (at most the session's give-back deadline).
    public func release(blockID: String) async {
        guard phase != .closed, let pane = panes[blockID] else { return }
        let order = (lastLayout.map { $0.tiledBlockIDs + $0.floatingBlockIDs } ?? Array(panes.keys))
            .filter { !released.contains($0) }
        released.insert(blockID)
        panes[blockID] = nil
        if focusedPane == blockID || focusedPane == nil {
            // In the whole window the neighbour must be one already shown.
            let candidates = mode == .whole ? order.filter { panes[$0] != nil || $0 == blockID } : order
            if let index = candidates.firstIndex(of: blockID) {
                let after = candidates[(index + 1)...].first
                let before = candidates[..<index].last
                focusedPane = after ?? before
            } else {
                focusedPane = panes.keys.sorted().first
            }
        }
        closings += 1
        let id = closings
        let task = Task {
            await pane.close()
            self.closing[id] = nil
        }
        closing[id] = task
        await task.value
    }

    /// Undoes `release(blockID:)` (the close it was for failed): the pane is shown again where the
    /// current mode shows it.
    public func readmit(blockID: String) {
        guard phase != .closed, released.remove(blockID) != nil, let lastLayout else { return }
        apply(layout: lastLayout, mode: mode)
    }

    /// The app went to the background: every shown pane gives its block back but keeps its
    /// connections (`BlockSession.park()`). Returns once all have (each waits at most its deadline).
    public func park() async {
        guard phase != .closed else { return }
        phase = .parked
        await forEachPane { await $0.park() }
    }

    /// Back in the foreground within the grace period: every pane takes its block again.
    public func unpark() {
        guard phase != .closed else { return }
        phase = .active
        for pane in panes.values {
            pane.open()  // a pane shown while parked; does nothing for the others
            pane.unpark()
        }
    }

    /// The grace period ran out: every pane gives its block back and closes its stream.
    public func suspend() async {
        guard phase != .closed else { return }
        phase = .suspended
        await forEachPane { await $0.suspend() }
    }

    /// Starts every pane over after `suspend()` or a failure that stopped retrying.
    public func reconnect() {
        guard phase != .closed else { return }
        phase = .active
        for pane in panes.values {
            pane.open()  // a pane shown while parked or suspended; does nothing for the others
            pane.reconnect()
        }
    }

    /// The network came back or changed: every disconnected pane tries again now.
    public func networkChanged() {
        guard phase != .closed else { return }
        for pane in panes.values { pane.networkChanged() }
    }

    /// The page is going away: gives every pane back and waits for all, including panes hidden
    /// earlier whose give-back is still in flight. Final; a second call waits for the first.
    ///
    /// Mandatory before the window session is dropped: until then its panes keep their blocks
    /// (the Mac's panes stay at the phone's size) and their connections.
    public func close() async {
        if let closeTask {
            await closeTask.value
            return
        }
        phase = .closed
        let pending = Array(closing.values)
        let shown = Array(panes.values)
        panes = [:]
        mode = .none
        focusedPane = nil
        let task = Task {
            await withTaskGroup(of: Void.self) { group in
                for pane in shown { group.addTask { await pane.close() } }
            }
            for task in pending { await task.value }
        }
        closeTask = task
        await task.value
    }

    // MARK: private

    private func closeInBackground(_ pane: BlockSession) {
        closings += 1
        let id = closings
        closing[id] = Task {
            await pane.close()
            self.closing[id] = nil
        }
    }

    /// Runs `body` on every shown pane in parallel and waits for all.
    private func forEachPane(_ body: @escaping @Sendable (BlockSession) async -> Void) async {
        let panes = Array(self.panes.values)
        await withTaskGroup(of: Void.self) { group in
            for pane in panes { group.addTask { await body(pane) } }
        }
    }
}

/// Passes a renderer's grid sizes on only once they have been stable for `quiet` (keyboard
/// animations, rotation and sidebar changes report several sizes in a row).
///
/// Sizes without columns or rows (a view not laid out yet) are dropped. The first size passes at
/// once, so opening is not delayed. Each later size waits `quiet`; a newer size meanwhile replaces
/// it, so a burst passes only its last size. When the upstream ends, a size still waiting passes at
/// once and the stream finishes. Sizes come out in upstream order: a replaced size never follows
/// a newer one.
public final class DebouncedSizes: Sendable {
    /// The quiet time the app uses. `BlockSession`'s `SizePolicy` debounces later resizes by another
    /// 200 ms, so a resize goes out about 250 ms after the area settles.
    public static let standardQuiet: Duration = .milliseconds(50)

    public let sizes: AsyncStream<GridSize>

    /// `sleep` defaults to `Task.sleep` (never a closure default argument: see `BlockSession.init`).
    public init(upstream: AsyncStream<GridSize>, quiet: Duration, sleep: SizePolicy.Sleep? = nil) {
        let sleep = sleep ?? { try await Task.sleep(for: $0) }
        let (sizes, sink) = AsyncStream.makeStream(of: GridSize.self)
        self.sizes = sizes
        let state = DebounceState(sink: sink)
        let pump = Task {
            var first = true
            for await size in upstream {
                guard size.columns > 0, size.rows > 0 else { continue }
                if first {
                    first = false
                    state.pass(size)
                    continue
                }
                state.hold(size) { generation in
                    Task {
                        do { try await sleep(quiet) } catch { return }
                        state.fire(generation)
                    }
                }
            }
            state.finish()
        }
        sink.onTermination = { _ in
            pump.cancel()
            state.terminate()
        }
    }
}

/// The size waiting out the quiet time and its timer. Every yield happens under the lock, after
/// checking that the size is still current, so sizes never come out of order.
private final class DebounceState: Sendable {
    private struct State {
        var generation = 0
        var pending: GridSize?
        var timer: Task<Void, Never>?
        /// The upstream ended or the consumer went away: nothing more is yielded or started.
        var finished = false
    }
    private let state = Mutex(State())
    private let sink: AsyncStream<GridSize>.Continuation

    init(sink: AsyncStream<GridSize>.Continuation) { self.sink = sink }

    /// Passes `size` at once.
    func pass(_ size: GridSize) {
        state.withLock { s in
            guard !s.finished else { return }
            sink.yield(size)
        }
    }

    /// Makes `size` the one waiting: cancels the previous timer and starts `makeTimer(generation)`,
    /// both under the lock, so a timer started after `terminate()` cannot be left running.
    func hold(_ size: GridSize, timer makeTimer: (Int) -> Task<Void, Never>) {
        state.withLock { s in
            guard !s.finished else { return }
            s.generation += 1
            s.timer?.cancel()
            s.pending = size
            s.timer = makeTimer(s.generation)
        }
    }

    /// The timer of `generation` ran out: passes the waiting size if it is still that one.
    func fire(_ generation: Int) {
        state.withLock { s in
            guard !s.finished, s.generation == generation, let size = s.pending else { return }
            s.pending = nil
            s.timer = nil
            sink.yield(size)
        }
    }

    /// The upstream ended: passes the waiting size, if any, and finishes the stream.
    func finish() {
        let finishing = state.withLock { s -> Bool in
            guard !s.finished else { return false }
            s.finished = true
            s.timer?.cancel()
            s.timer = nil
            if let size = s.pending { sink.yield(size) }
            s.pending = nil
            return true
        }
        // Outside the lock: `finish()` runs `onTermination`, which takes it again.
        if finishing { sink.finish() }
    }

    /// The consumer went away.
    func terminate() {
        state.withLock { s in
            s.finished = true
            s.timer?.cancel()
            s.timer = nil
            s.pending = nil
        }
    }
}
