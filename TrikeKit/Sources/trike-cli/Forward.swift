import ArgumentParser
import Foundation
import TrikeClient
import TrikeProtocol
import TrikeSession

/// Forwards a local port to a port on a session's machine through a Rex tunnel block, until
/// Ctrl-C (`Tunnel`).
struct Forward: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Forward a local port to a port on a session's machine (through a tunnel block).")

    @OptionGroup var server: ServerOptions
    @Argument(help: "The session ID (session:<uuid>)") var session: String
    @Argument(help: "The port on the session's machine") var port: Int
    @Option(help: "The local port on 127.0.0.1 (default: a free one)") var local: Int = 0
    @Option(help: "The host the tunnel dials on that machine") var host = "127.0.0.1"
    @Flag(help: "Print the tunnel's log lines to stderr") var verbose = false
    @Option(
        name: .customLong("new-client-after"),
        help: ArgumentHelp(
            "Experiment: after N seconds, replace the control connection with a new client (the tunnel "
                + "block loses its owner)", visibility: .hidden))
    var newClientAfter: Double?

    func validate() throws {
        guard (1...65535).contains(port) else { throw ValidationError("the port must be 1 to 65535") }
        guard (0...65535).contains(local) else { throw ValidationError("--local must be 0 to 65535") }
    }

    func run() async throws {
        setvbuf(stdout, nil, _IOLBF, 0)  // the URL line shows at once when stdout is a pipe
        if verbose {
            TrikeLog.sink = StderrLog()
            TrikeLog.recording = true
        }
        let endpoint = try server.serverEndpoint()
        let directory = Directory(connector: { token in
            try await ControlClient.connect(to: endpoint, name: "trike-cli forward", reconnectToken: token)
        })
        let tunnel = Tunnel(
            sessionID: session, targetPort: port, controls: directory, endpoint: { endpoint }, localPort: local,
            targetHost: host)
        let localPort: Int
        do {
            localPort = try await tunnel.start()
        } catch {
            await directory.disconnect()
            print("failed: \(error)")
            throw ExitCode(1)
        }
        print("forwarding http://127.0.0.1:\(localPort)/ to \(host):\(port) (Ctrl-C to stop)")
        if let blockID = await tunnel.blockID { eprint("tunnel block \(blockID)") }

        if let newClientAfter {
            Task {
                try? await Task.sleep(for: .seconds(newClientAfter))
                await directory.disconnect()  // forgets the token: the next connect is a new client
                eprint("control connection replaced by a new client")
            }
        }

        await waitForInterrupt()
        eprint("stopping")
        await tunnel.stop()
        await directory.disconnect()
    }
}

/// Returns on SIGINT or SIGTERM.
private func waitForInterrupt() async {
    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    let queue = DispatchQueue(label: "trike-cli.signals")
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        let once = OnceFlag()
        let sources = [SIGINT, SIGTERM].map { DispatchSource.makeSignalSource(signal: $0, queue: queue) }
        for source in sources {
            source.setEventHandler {
                guard once.claim() else { return }
                for source in sources { source.cancel() }
                continuation.resume()
            }
            source.resume()
        }
    }
}

private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func claim() -> Bool {
        lock.withLock {
            defer { done = true }
            return !done
        }
    }
}

/// TrikeKit's log lines on stderr (`--verbose`).
struct StderrLog: LogSink {
    func log(_ category: String, _ message: String) {
        eprint("[\(category)] \(message)")
    }
}
