import ArgumentParser
import Darwin
import Foundation
import TrikeClient
import TrikeProtocol
import TrikeSession

enum SeedMode: String, ExpressibleByArgument, Sendable {
    case a  // format before opening the stream
    case b  // format after the first Rex message; VT arriving meanwhile is dropped
}

/// Mirrors one Rex terminal block in the local terminal.
/// Ctrl-] q quit · Ctrl-] r drop + RESUME · Ctrl-] f restart with a new ticket · Ctrl-] Ctrl-] literal Ctrl-].
@MainActor
final class TerminalMirror {
    private enum PendingSwitch { case resume, restart }

    private static let ris: [UInt8] = [0x1B, 0x63]  // full reset

    private let control: ControlClient
    private let endpoint: ServerEndpoint
    private let sessionID: String
    private let blockID: String
    private let seedMode: SeedMode
    private let own: Bool
    private let resumeSkew: Int64
    private let forwardReplies: Bool
    private let log: FileLog
    private let rawStream: FileHandle

    private var data: DataClient?
    private var parser: TerminalStreamParser?
    private var seenMessage = false
    private var holding = false
    private var heldBytes = 0
    private var pendingSwitch: PendingSwitch?
    private var quitRequested = false
    private var failure: Error?
    private var pendingEscape = false
    /// An incomplete CSI sequence at the end of the last read, waiting for the rest.
    private var inputCarry: [UInt8] = []
    private var carryGeneration = 0
    private var utf8Carry: [UInt8] = []
    /// Set once run() starts tearing down: nothing may write to the terminal or resize the block after it.
    private var stopped = false
    /// The latest chained resize (SIGWINCH), awaited before the size is restored.
    private var resizing: Task<Void, Never>?
    /// Bytes written to the raw `.bin` so far (marks stream boundaries in the log).
    private var rawOffset: UInt64 = 0
    /// closeInfo when the server, not us, closed the data connection.
    private var serverClose: String?
    private var outgoing: [String] = []
    private var sending = false
    private var originalSize: JSONValue?
    /// Set once own_block succeeds; guards the disown + size restore on every exit path.
    private var owned = false
    private var sources: [any DispatchSourceProtocol] = []

    init(
        control: ControlClient, endpoint: ServerEndpoint, sessionID: String, blockID: String,
        seedMode: SeedMode, own: Bool, resumeSkew: Int64, forwardReplies: Bool, logPath: String, rawPath: String
    ) throws {
        self.control = control
        self.endpoint = endpoint
        self.sessionID = sessionID
        self.blockID = blockID
        self.seedMode = seedMode
        self.own = own
        self.resumeSkew = resumeSkew
        self.forwardReplies = forwardReplies
        log = try FileLog(path: logPath)
        FileManager.default.createFile(atPath: rawPath, contents: nil)
        rawStream = try FileHandle(forWritingTo: URL(fileURLWithPath: rawPath))
    }

    // MARK: lifecycle

    func run(ticket: String?) async throws {
        let rawMode: RawMode
        do {
            try await prepareSize()
            rawMode = try RawMode.enable()
        } catch {
            // own_block may have succeeded before the failure; give the block back.
            do { try await restoreSize() } catch let restoreError { log.write("restoring size failed: \(restoreError)") }
            throw error
        }
        var runError: Error?
        do {
            installSources()
            try await startStream(ticket: ticket)
            try await pumpLoop()
        } catch {
            runError = error
            if failure == nil { log.write("error: \(error)") }  // requestQuit already logged `failure`
        }
        for source in sources { source.cancel() }
        stopped = true
        writeOut(Self.ris)
        rawMode.restore()
        if let serverClose { eprint("data connection closed by server: \(serverClose)") }
        await resizing?.value
        do {
            try await restoreSize()
        } catch {
            log.write("restoring size failed: \(error)")
            if runError == nil { runError = error }
        }
        await data?.close()
        try? rawStream.close()
        if let error = runError ?? failure { throw error }
    }

    private func requestQuit(_ error: Error?) {
        if let error, failure == nil {
            failure = error
            log.write("error: \(error)")
        }
        quitRequested = true
        if let data { Task { await data.close() } }
    }

    // MARK: stream

    private func startStream(ticket: String?) async throws {
        if seedMode == .a { try await writeSeed() }
        let stream = try await openTerminalStream(
            control: control, endpoint: endpoint, sessionID: sessionID, blockID: blockID, ticket: ticket)
        guard let welcome = await stream.welcome else { throw ProtocolViolation("no WELCOME") }
        data = stream
        parser = TerminalStreamParser(nonce: welcome.nonce)
        seenMessage = false
        log.write("stream open: nonce=\(welcome.nonce) resume_window_ms=\(welcome.resumeWindowMs)")
    }

    private func pumpLoop() async throws {
        while true {
            if let failure { throw failure }
            if quitRequested { return }
            guard let stream = data else { return }
            if let chunk = try await stream.receive() {
                rawStream.write(Data(chunk))
                rawOffset += UInt64(chunk.count)
                handle(try parser!.feed(chunk))
                continue
            }
            // The connection closed. Our own Ctrl-] r / f / q caused it, or the server did.
            if let failure { throw failure }
            if quitRequested { return }
            // pendingSwitch stays set until the new connection is up, so another Ctrl-] r / f
            // cannot call drop()/close() and abort the handshake (DataClient retires it too).
            switch pendingSwitch {
            case .resume:
                // The pump saw nil, so the drain is finished and `received` is final.
                let received = await stream.received
                if await stream.lastDrainCutOff {
                    log.write("drain cut off before the server's close; the RESUME count may be short")
                }
                let wanted = Int64(received) + resumeSkew
                if wanted < 0 { log.write("RESUME count \(wanted) is negative; clamped to 0") }
                let count = UInt64(max(0, wanted))
                log.write(
                    "RESUME with count \(count) (received \(received), skew \(resumeSkew)) at .bin offset \(rawOffset)")
                do {
                    try await stream.resume(count: count)
                } catch {
                    if quitRequested { return }  // Ctrl-] q closed the client mid-handshake
                    throw error
                }
                pendingSwitch = nil
                log.write("resumed")
            case .restart:
                try await startStream(ticket: nil)
                pendingSwitch = nil
                log.write("restarted stream at .bin offset \(rawOffset)")
            case nil:
                let info = await stream.closeInfo
                serverClose = info
                log.write("data connection closed by server: \(info)")
                return
            }
        }
    }

    private func handle(_ events: [StreamEvent]) {
        for event in events {
            switch event {
            case .snapshot:
                continue
            case .message(let offset, let payload):
                log.write("rex message @\(offset): \(payload.compactJSON)")
                if !seenMessage {
                    seenMessage = true
                    if seedMode == .b {
                        holding = true
                        Task { await self.seedAfterFirstMessage() }
                    }
                }
            case .vt(_, let bytes):
                if holding { heldBytes += bytes.count } else { writeOut(bytes) }
            }
        }
    }

    private func seedAfterFirstMessage() async {
        guard !stopped else { return }
        do {
            try await writeSeed()
            log.write("seed b: dropped \(heldBytes) bytes of VT that arrived during format")
        } catch {
            requestQuit(error)
        }
        heldBytes = 0
        holding = false
    }

    private func writeSeed() async throws {
        // Paged (`max_bytes` + `blob_read`): a long scrollback exceeds Rex's 1 MiB response limit.
        let content = try await BlockSession.fetchSeed(
            control: control, sessionID: sessionID, blockID: blockID, pageBytes: BlockSession.seedPageBytes,
            proceed: { !self.stopped })
        guard let content, !stopped else {
            log.write("seed (\(seedMode.rawValue)) discarded: mirror already stopped")
            return
        }
        log.write("seed (\(seedMode.rawValue)): \(content.utf8.count) bytes")
        writeOut(Self.ris + Array(content.utf8))
    }

    private func writeOut(_ bytes: [UInt8]) {
        FileHandle.standardOutput.write(Data(bytes))
    }

    // MARK: input

    private func installSources() {
        let input = DispatchSource.makeReadSource(fileDescriptor: STDIN_FILENO, queue: .main)
        input.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.readInput() } }
        input.resume()
        sources.append(input)
        if own {
            signal(SIGWINCH, SIG_IGN)
            let winch = DispatchSource.makeSignalSource(signal: SIGWINCH, queue: .main)
            winch.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.followLocalSize() } }
            winch.resume()
            sources.append(winch)
        }
    }

    private func readInput() {
        var buffer = [UInt8](repeating: 0, count: 4096)
        let n = read(STDIN_FILENO, &buffer, buffer.count)
        guard n > 0 else {
            requestQuit(nil)
            return
        }
        let chunk = Array(buffer[..<n])
        // Terminal query replies (and keys in kitty / modifyOtherKeys modes) start with ESC.
        // Plain typed text is never logged.
        if chunk.contains(0x1B) { log.write("input: \(escapedForLog(chunk))") }
        processInput(inputCarry + chunk, flushing: false, moreQueued: n == buffer.count)
    }

    /// Splits input into keys and replies, handles Ctrl-] commands, drops replies and sends the rest.
    /// Unless `flushing`, an incomplete CSI/DCS/OSC at the end is kept in `inputCarry` for the next
    /// read (or a timed flush). A lone trailing ESC is the Escape key and goes out at once, unless the
    /// read filled the buffer (`moreQueued`), when it is more likely the start of a split sequence.
    private func processInput(_ bytes: [UInt8], flushing: Bool, moreQueued: Bool = false) {
        inputCarry = []
        var typed: [UInt8] = []
        var i = 0
        while i < bytes.count {
            let heldEscape = moreQueued && !flushing && i == bytes.count - 1 && bytes[i] == 0x1B
            guard !heldEscape,
                let (key, length) = scanInputKey(bytes, at: i) ?? (flushing ? (.other, bytes.count - i) : nil)
            else {
                inputCarry = Array(bytes[i...])
                scheduleCarryFlush()
                break
            }
            let raw = bytes[i..<(i + length)]
            i += length
            // The local terminal answering a query that came through the stream. Rex's own terminal
            // already answered it; forwarding ours would give the remote program wrong data (e.g. a
            // size report for this window) or leave late replies as text in the shell.
            // A reply between Ctrl-] and its command key does not cancel the command.
            if key == .reply {
                if forwardReplies {
                    typed += raw
                } else {
                    log.write("dropped reply: \(escapedForLog(Array(raw)))")
                }
                continue
            }
            if pendingEscape {
                switch key {
                case .release:
                    continue  // e.g. the release of Ctrl-] itself under kitty event reporting
                case .controlBracket:
                    typed += raw  // Ctrl-] Ctrl-]: send Ctrl-] in whatever encoding the terminal used
                case .letter(UInt8(ascii: "q")):
                    requestQuit(nil)
                    return
                case .letter(UInt8(ascii: "r")): requestSwitch(.resume)
                case .letter(UInt8(ascii: "f")): requestSwitch(.restart)
                default: log.write("unknown escape command \(escapedForLog(Array(raw)))")
                }
                pendingEscape = false
                continue
            }
            if key == .controlBracket {
                pendingEscape = true
            } else {
                typed += raw
            }
        }
        guard !typed.isEmpty else { return }
        let (complete, rest) = splitIncompleteUTF8(utf8Carry + typed)
        utf8Carry = rest
        if !complete.isEmpty { enqueue(String(decoding: complete, as: UTF8.self)) }
    }

    /// Sends an incomplete sequence on as typed bytes if nothing completes it: after 50 ms for a CSI,
    /// 1 s for a DCS/OSC (a reply split across reads; or Alt-P / Alt-], which look like the start of one).
    private func scheduleCarryFlush() {
        carryGeneration += 1
        let generation = carryGeneration
        let isControlString = inputCarry.count > 1 && inputCarry[1] != UInt8(ascii: "[")
        let delay: DispatchTimeInterval = isControlString ? .seconds(1) : .milliseconds(50)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.stopped, self.carryGeneration == generation, !self.inputCarry.isEmpty
                else { return }
                self.processInput(self.inputCarry, flushing: true)
            }
        }
    }

    private func requestSwitch(_ kind: PendingSwitch) {
        guard pendingSwitch == nil, let data else { return }
        pendingSwitch = kind
        Task {
            switch kind {
            case .resume: await data.drop()
            case .restart: await data.close()
            }
        }
    }

    private func enqueue(_ text: String) {
        outgoing.append(text)
        guard !sending else { return }
        sending = true
        Task {
            while !outgoing.isEmpty {
                let batch = outgoing.joined()
                outgoing.removeAll()
                do {
                    _ = try await control.blockCall(
                        sessionID: sessionID, blockID: blockID, method: "com.superlogical.terminal.write",
                        args: ["data": .string(batch)])
                } catch {
                    requestQuit(error)
                    break
                }
            }
            sending = false
        }
    }

    // MARK: size

    private func prepareSize() async throws {
        let size = try await control.blockCall(
            sessionID: sessionID, blockID: blockID, method: "com.superlogical.terminal.size")
        let local = terminalSize()
        log.write("block size \(size.compactJSON); local \(local.columns)x\(local.rows)")
        if own {
            var original: [String: JSONValue] = ["columns": size["columns"] ?? .null, "rows": size["rows"] ?? .null]
            if let w = size["cell_width_px"]?.intValue, let h = size["cell_height_px"]?.intValue, w > 0, h > 0 {
                original["cell_width_px"] = .int(w)
                original["cell_height_px"] = .int(h)
            }
            originalSize = .object(original)
            let owners = try await control.call(
                "session.own_block",
                ["session_id": .string(sessionID), "block_ids": [.string(blockID)], "mode": "take"])
            owned = true
            log.write("own_block: \(owners.compactJSON)")
            try await applyLocalSize()
        } else if size["columns"]?.intValue != local.columns || size["rows"]?.intValue != local.rows {
            eprint(
                "warning: block is \(size["columns"]?.intValue ?? 0)x\(size["rows"]?.intValue ?? 0) but this terminal is "
                    + "\(local.columns)x\(local.rows); output may be garbled (use --own to take the block)")
        }
    }

    private func applyLocalSize() async throws {
        let local = terminalSize()
        _ = try await control.blockCall(
            sessionID: sessionID, blockID: blockID, method: "com.superlogical.terminal.resize",
            args: ["columns": .int(local.columns), "rows": .int(local.rows)])
        log.write("resized block to \(local.columns)x\(local.rows)")
    }

    /// Resizes are chained so at most one is in flight; run() awaits the chain before restoring.
    private func followLocalSize() {
        guard !stopped else { return }
        let previous = resizing
        resizing = Task {
            await previous?.value
            guard !stopped else { return }
            do { try await applyLocalSize() } catch { requestQuit(error) }
        }
    }

    /// Disowns and restores the original size; a no-op unless own_block succeeded.
    private func restoreSize() async throws {
        guard owned else { return }
        let owners = try await control.call(
            "session.disown_block", ["session_id": .string(sessionID), "block_ids": [.string(blockID)]])
        log.write("disown_block: \(owners.compactJSON)")
        if let originalSize {
            _ = try await control.blockCall(
                sessionID: sessionID, blockID: blockID, method: "com.superlogical.terminal.resize", args: originalSize)
            log.write("restored size \(originalSize.compactJSON)")
        }
    }
}

struct MirrorCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mirror",
        abstract: "Mirror a terminal block in this terminal (Ctrl-] q quit · r resume · f restart).")

    @OptionGroup var server: ServerOptions
    @Option var session: String
    @Option var block: String
    @Flag(help: "Take the block and size it to this terminal") var own = false
    @Option(help: "a: format before the stream; b: format after the first Rex message") var seed: SeedMode = .b
    // .unconditional so `--resume-skew -1` is read as a value, not as an unknown flag.
    @Option(name: .customLong("resume-skew"), parsing: .unconditional, help: "Add N to the byte count sent by Ctrl-] r") var resumeSkew: Int64 = 0
    @Flag(
        name: .customLong("forward-replies"),
        help: "Forward this terminal's answers to queries (DA, DECRPM, size reports, OSC, DCS) instead of dropping them")
    var forwardReplies = false

    func run() async throws {
        guard isatty(STDIN_FILENO) == 1 else { throw ValidationError("mirror needs a terminal on stdin") }
        let endpoint = try server.serverEndpoint()
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: Date())
        let logPath = "/tmp/trike-mirror-\(stamp).log"
        let rawPath = "/tmp/trike-mirror-\(stamp).bin"
        eprint("log: \(logPath)\nraw stream: \(rawPath)\nCtrl-] q quit · r resume · f restart")

        let control = try await ControlClient.connect(to: endpoint)
        do {
            let boot = try await control.bootstrap(sessionID: session)
            try await Self.runMirror(
                control: control, endpoint: endpoint, session: session, block: block, seed: seed, own: own,
                resumeSkew: resumeSkew, forwardReplies: forwardReplies, logPath: logPath, rawPath: rawPath,
                ticket: ControlClient.ticket(in: boot, blockID: block))
        } catch {
            await control.close()
            eprint("mirror stopped: \(error) (see \(logPath))")
            throw ExitCode.failure
        }
        await control.close()
    }

    @MainActor
    static func runMirror(
        control: ControlClient, endpoint: ServerEndpoint, session: String, block: String, seed: SeedMode,
        own: Bool, resumeSkew: Int64, forwardReplies: Bool, logPath: String, rawPath: String, ticket: String?
    ) async throws {
        let mirror = try TerminalMirror(
            control: control, endpoint: endpoint, sessionID: session, blockID: block, seedMode: seed, own: own,
            resumeSkew: resumeSkew, forwardReplies: forwardReplies, logPath: logPath, rawPath: rawPath)
        try await mirror.run(ticket: ticket)
    }
}
