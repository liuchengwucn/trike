import ArgumentParser
import Foundation
import TrikeClient
import TrikeProtocol
import TrikeSession

/// Follows the live directory for a while and prints what changes (a live check).
struct Watch: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Follow sessions, blocks, titles and program status live (LiveDirectory).")

    @OptionGroup var server: ServerOptions
    @Option(help: "How long to watch") var seconds: Int = 20

    func run() async throws {
        setvbuf(stdout, nil, _IOLBF, 0)  // line by line, also into a file
        let endpoint = try server.serverEndpoint()
        let directory = Directory { token in
            try await ControlClient.connect(to: endpoint, name: "trike-cli watch", reconnectToken: token)
        }
        let live = LiveDirectory(controls: directory)
        let printer = Task {
            var printer = ChangePrinter()
            for await update in live.updates { printer.print(update) }
        }
        await live.start()
        try? await Task.sleep(for: .seconds(seconds))
        await live.stop()
        await directory.disconnect()
        printer.cancel()
    }
}

/// Prints only what changed since the last update: the phase, session lines and block lines.
private struct ChangePrinter {
    private var phase: LiveDirectory.Phase?
    private var sessionLines: [String: String] = [:]
    private var blockLines: [String: String] = [:]

    mutating func print(_ update: LiveDirectoryUpdate) {
        if update.phase != phase {
            phase = update.phase
            Swift.print("phase \(update.phase) (sync \(update.syncGeneration))")
        }
        let model = update.model
        var seenSessions = Set<String>()
        var seenBlocks = Set<String>()
        for session in model.sessions() {
            seenSessions.insert(session.id)
            let counts = session.counts
            let line =
                "session \(session.label) | \(session.terminalCount) terminals | blocked \(counts.blocked) working \(counts.working) error \(counts.error)"
            if sessionLines[session.id] != line {
                sessionLines[session.id] = line
                Swift.print(line)
            }
            for block in model.blocks(sessionID: session.id, me: update.clientID) {
                seenBlocks.insert(block.id)
                let status = block.status.map { "\($0.state) \($0.text ?? "")" } ?? "-"
                let line =
                    "\(session.label) | \(block.windowLabel ?? "-") | \(block.id.suffix(8)) | \(block.title ?? "-") | \(status)"
                if blockLines[block.id] != line {
                    blockLines[block.id] = line
                    Swift.print(line)
                }
            }
        }
        for gone in Set(sessionLines.keys).subtracting(seenSessions) {
            Swift.print("gone: \(sessionLines.removeValue(forKey: gone) ?? gone)")
        }
        for gone in Set(blockLines.keys).subtracting(seenBlocks) {
            Swift.print("gone: \(blockLines.removeValue(forKey: gone) ?? gone)")
        }
    }
}
