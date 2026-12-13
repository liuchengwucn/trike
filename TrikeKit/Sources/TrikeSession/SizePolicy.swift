import TrikeProtocol

/// Owns one block at the phone's size while it is on screen, and gives it back afterwards
/// (a block's size follows its owner; a `resize` from anyone else waits until they own it).
///
/// `take` remembers the block's size (the Mac's), takes the block and resizes it to the phone's
/// grid. Later grid changes (keyboard, rotation) are debounced: only a size that holds for
/// `debounce` is sent. `release` disowns the block and, if nobody owns it afterwards, resizes it
/// back to the remembered size.
@MainActor
public final class SizePolicy {
    public typealias Sleep = @Sendable (Duration) async throws -> Void

    public static let debounce: Duration = .milliseconds(200)

    private let sessionID: String
    private let blockID: String
    private let sleep: Sleep
    /// The block's size before we first took it. Kept until a `release` has restored it (or found
    /// another owner), so a `take` after a reconnect, or after a give-back that failed, does not
    /// record our own size as the one to restore.
    public private(set) var original: GridSize?
    /// `own_block` was sent and the block has not been given back.
    public private(set) var owned = false
    /// Called when a debounced resize fails (the screen keeps working, the size is out of sync),
    /// with the connection it was sent on. Not called for a resize that a later `take` or `release`
    /// made stale.
    public var onResizeFailure: ((Error, any ControlTransport) -> Void)?
    /// Called when a debounced resize went through.
    public var onResized: (() -> Void)?

    /// The size of the last resize sent, while in flight too; nil after a failure (so the same
    /// size is tried again).
    private var lastSent: GridSize?
    /// A debounced resize still waiting out the debounce: a newer size cancels it.
    private var pending: Task<Void, Never>?
    /// A debounced resize already sent. Never cancelled: the server applies it anyway, and a
    /// cancelled request only throws `CancellationError` here (which looked like a failed resize).
    private var sending: Task<Void, Never>?
    /// Bumped by `take` and `release`; an older `take`, a debounced resize from before, or the
    /// clean-up at the end of an older `release` sees it change and stops.
    private var epoch = 0

    /// `sleep` defaults to `Task.sleep`. It is an optional rather than a closure default argument:
    /// see the note on `BlockSession.init`.
    public init(sessionID: String, blockID: String, sleep: Sleep? = nil) {
        self.sessionID = sessionID
        self.blockID = blockID
        self.sleep = sleep ?? { try await Task.sleep(for: $0) }
    }

    /// Records the current size (unless one is already recorded), takes the block, resizes it to `size`.
    /// The caller must not overlap it with a `release` still in flight (`BlockSession` waits for its
    /// give-back first): `terminal.size` would read our own size and `own_block` would race the disown.
    public func take(_ size: GridSize, control: any ControlTransport) async throws {
        epoch += 1
        let epoch = self.epoch
        cancelPending()
        if original == nil {
            let current = try await control.blockRequest(
                sessionID: sessionID, blockID: blockID, method: "com.superlogical.terminal.size")
            guard epoch == self.epoch else { throw CancellationError() }
            original = GridSize(sizeResult: current)
        }
        owned = true
        _ = try await control.request(
            "session.own_block",
            ["session_id": .string(sessionID), "block_ids": [.string(blockID)], "mode": "take"])
        // A release() meanwhile has already disowned (ordered after own_block on the connection).
        guard epoch == self.epoch else { throw CancellationError() }
        try await resize(to: size, control: control)
    }

    /// A new grid size from the renderer: resized once it has held for `debounce`.
    public func sizeChanged(_ size: GridSize, control: any ControlTransport) {
        guard owned, size != lastSent else {
            cancelPending()
            return
        }
        cancelPending()
        let sleep = self.sleep
        let epoch = self.epoch
        pending = Task {
            do { try await sleep(Self.debounce) } catch { return }
            guard !Task.isCancelled, epoch == self.epoch else { return }
            // From here on the request is out: a newer size no longer cancels this task.
            self.sending = self.pending
            self.pending = nil
            do {
                try await self.resize(to: size, control: control)
                guard epoch == self.epoch else { return }
                self.onResized?()
            } catch {
                guard epoch == self.epoch else { return }
                self.onResizeFailure?(error, control)
            }
        }
    }

    /// `sizeChanged`, but sent even if it is the size sent last: the block may have been resized by
    /// someone else meanwhile (our control connection was lost and continued).
    public func resendSize(_ size: GridSize, control: any ControlTransport) {
        lastSent = nil
        sizeChanged(size, control: control)
    }

    /// Waits for a debounced resize in flight (tests).
    public func settle() async {
        await pending?.value
        await sending?.value
    }

    /// Disowns the block, then resizes it back to the recorded size if nobody owns it now.
    /// Returns true if the size was restored. Without a control connection only forgets the
    /// ownership: the server hands the block back by itself when our connection goes away.
    ///
    /// The recorded size is forgotten only once it has been restored, or when another client owns
    /// the block now (its size is theirs to set). Without a connection, or when the give-back fails,
    /// it is kept, so the next `take` restores to it instead of recording our own size.
    @discardableResult
    public func release(control: (any ControlTransport)?) async throws -> Bool {
        epoch += 1
        let epoch = self.epoch
        cancelPending()
        guard owned else { return false }
        owned = false
        lastSent = nil
        guard let control else { return false }
        let result = try await control.request(
            "session.disown_block", ["session_id": .string(sessionID), "block_ids": [.string(blockID)]])
        let entry = result["blocks"]?.arrayValue?.first { $0["block_id"]?.stringValue == blockID }
        if entry?["owner"]?.stringValue != nil {
            if epoch == self.epoch { original = nil }
            return false
        }
        guard let original else { return false }
        _ = try await control.blockRequest(
            sessionID: sessionID, blockID: blockID, method: "com.superlogical.terminal.resize",
            args: original.resizeArgs)
        // A `take` meanwhile reused the recorded size and still needs it.
        if epoch == self.epoch { self.original = nil }
        return true
    }

    private func resize(to size: GridSize, control: any ControlTransport) async throws {
        lastSent = size
        do {
            _ = try await control.blockRequest(
                sessionID: sessionID, blockID: blockID, method: "com.superlogical.terminal.resize",
                args: size.resizeArgs)
        } catch {
            if lastSent == size { lastSent = nil }
            throw error
        }
    }

    private func cancelPending() {
        pending?.cancel()
        pending = nil
    }
}
