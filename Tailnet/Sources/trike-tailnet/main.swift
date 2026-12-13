// trike-tailnet: tries the in-process Tailscale node on the Mac before it goes into the app.
// Each command starts the node from the state saved by `up` and closes it on exit.
// Privacy: the login URL goes to stdout only; nothing here prints the proxy password, and peer
// names and addresses are printed only by `status --peers` and `ping`, to the terminal.

import ArgumentParser
import Foundation
import TailnetKit
import TrikeClient

struct NodeOptions: ParsableArguments {
    @Option(help: "The tailnet device name")
    var hostname = "trike-cli-test"

    /// ~/Library/Application Support/trike-tailnet-cli/
    static var stateDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("trike-tailnet-cli", isDirectory: true)
    }

    /// The CLI's node is ephemeral: the tailnet drops it soon after it goes offline.
    func start() async throws -> TailnetNode {
        try await TailnetNode.start(directory: Self.stateDirectory, hostname: hostname, ephemeral: true)
    }
}

/// Polls the node's state until `done` holds or `timeout` passes; returns the last state.
func waitForState(
    _ node: TailnetNode, timeout: Duration, every interval: Duration = .milliseconds(500),
    until done: (TailnetState) -> Bool
) async -> TailnetState? {
    let deadline = ContinuousClock.now + timeout
    var last: TailnetState?
    while ContinuousClock.now < deadline {
        last = await node.state()
        if let last, done(last) { return last }
        try? await Task.sleep(for: interval)
    }
    return last
}

/// Starts the node and waits until it runs; fails with a hint if it needs a login.
func runningNode(_ options: NodeOptions) async throws -> TailnetNode {
    let node = try await options.start()
    let state = await waitForState(node, timeout: .seconds(30)) { $0.running || $0.needsLogin }
    guard let state, state.running else {
        await node.close()
        throw ValidationError("the node is \(state?.backendState ?? "unknown"), not Running; run `trike-tailnet up` first")
    }
    return node
}

struct Up: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Bring the node up, logging in if needed, and wait until it runs.")

    @OptionGroup var node: NodeOptions
    @Option(help: "How long to wait for the login, in minutes") var wait = 15

    func run() async throws {
        let tailnet = try await node.start()
        var printedURL: String?
        let state = await waitForState(tailnet, timeout: .seconds(wait * 60)) { state in
            if state.needsLogin, let url = state.authURL, url != printedURL {
                print("open this URL to log in:")
                print(url)  // stdout only; never logged
                fflush(stdout)
                printedURL = url
            }
            return state.running
        }
        guard let state, state.running else {
            await tailnet.close()
            throw ValidationError("not Running after \(wait) min (state \(state?.backendState ?? "unknown"))")
        }
        print("Running as \(state.selfName ?? "?"), \(state.peers.filter(\.online).count) peers online")
        await tailnet.close()
    }
}

struct Status: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "The backend state, the device name and the number of online peers.")

    @OptionGroup var node: NodeOptions
    @Flag(help: "List the peers too") var peers = false

    func run() async throws {
        let tailnet = try await node.start()
        // Even with a saved login the backend says NeedsLogin briefly; a real NeedsLogin has a URL.
        let state = await waitForState(tailnet, timeout: .seconds(20)) { $0.running || $0.needsLogin }
        await tailnet.close()
        guard let state else { throw ValidationError("no state from the node") }
        print("state  \(state.backendState)")
        if state.running {
            print("self   \(state.selfName ?? "?")")
            print("peers  \(state.peers.filter(\.online).count) online of \(state.peers.count)")
            if peers {
                for peer in state.peers.sorted(by: { $0.name < $1.name }) {
                    print("       \(peer.online ? "online " : "offline")  \(peer.name)")
                }
            }
        } else if state.needsLogin {
            print("run `trike-tailnet up` to log in")
        } else if let error = state.error {
            print("error  \(error)")
        }
    }
}

struct Ping: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Disco-ping a peer: the path and the latency.")

    @OptionGroup var node: NodeOptions
    @Argument(help: "A peer's name, MagicDNS name or Tailscale IP") var host: String
    @Option(help: "How many pings") var count = 5

    func run() async throws {
        let tailnet = try await runningNode(node)
        let ok = await pingPeer(tailnet, host: host, count: count)
        await tailnet.close()
        if !ok { throw ExitCode.failure }
    }
}

/// Pings `host` `count` times, printing each path and latency; false if every ping failed.
func pingPeer(_ tailnet: TailnetNode, host: String, count: Int) async -> Bool {
    var failures = 0
    for index in 0..<max(1, count) {
        if index > 0 { try? await Task.sleep(for: .seconds(1)) }
        let ping = await tailnet.ping(host, timeout: .seconds(5))
        if ping.ok {
            let path = ping.path == "derp" ? "derp(\(ping.derpRegion ?? "?"))" : (ping.path ?? "?")
            print("\(path)  \(String(format: "%.1f", ping.latencyMs ?? 0)) ms")
        } else {
            failures += 1
            print("failed: \(ping.error ?? "unknown")")
        }
    }
    return failures < max(1, count)
}

/// Lists Rex sessions through the node's SOCKS5 proxy.
func listSessions(_ tailnet: TailnetNode, endpoint base: ServerEndpoint) async throws {
    guard let proxy = await tailnet.proxy() else { throw ValidationError("the proxy is down") }
    let control = try await ControlClient.connect(to: base.with(proxy: proxy))
    do {
        print("api_revision \(control.apiRevision)")
        let boot = try await control.call("session.bootstrap", ["event_scope": "session", "attach_session_ids": []])
        let sessions = boot["attach_all"]?["sessions"]?.arrayValue ?? []
        for session in sessions {
            print("\(session["session_id"]?.stringValue ?? "?")  '\(session["label"]?.stringValue ?? "")'")
        }
        print("\(sessions.count) sessions")
    } catch {
        await control.close()
        throw error
    }
    await control.close()
}

/// The whole check in one process. Separate commands can't do it with the CLI's ephemeral
/// node: once `up` exits, the tailnet drops the node, and the next command needs a new login.
struct Verify: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Log in if needed, ping a peer, list Rex sessions through the proxy, then log out.")

    @OptionGroup var node: NodeOptions
    @Option(help: "A peer to ping (the Rex node's name)") var ping: String
    @Option(help: "Rex server as wss://<tailnet node>[:port]") var endpoint: String
    @Option(help: "How long to wait for the login, in minutes") var wait = 15
    @Flag(help: "Keep the node logged in afterwards") var keep = false

    func run() async throws {
        let base = try ServerEndpoint(endpoint)
        let tailnet = try await node.start()
        var printedURL: String?
        let state = await waitForState(tailnet, timeout: .seconds(wait * 60)) { state in
            if state.needsLogin, let url = state.authURL, url != printedURL {
                print("open this URL to log in:")
                print(url)  // stdout only; never logged
                fflush(stdout)
                printedURL = url
            }
            return state.running
        }
        guard let state, state.running else {
            await tailnet.close()
            throw ValidationError("not Running after \(wait) min (state \(state?.backendState ?? "unknown"))")
        }
        print("Running as \(state.selfName ?? "?"), \(state.peers.filter(\.online).count) peers online")
        print("--- ping")
        let pinged = await pingPeer(tailnet, host: ping, count: 5)
        print("--- ls")
        var listed = true
        do {
            try await listSessions(tailnet, endpoint: base)
        } catch {
            listed = false
            print("ls failed: \(error)")
        }
        if !keep {
            do {
                try await tailnet.logout()
                print("logged out")
            } catch {
                print("logout: \(error.localizedDescription)")
            }
        }
        await tailnet.close()
        if !pinged || !listed { throw ExitCode.failure }
    }
}

struct Ls: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "List Rex sessions through the node's SOCKS5 proxy, like `trike-cli ls`.")

    @OptionGroup var node: NodeOptions
    @Option(help: "Rex server as wss://<tailnet node>[:port] or ws://…") var endpoint: String

    func run() async throws {
        let base = try ServerEndpoint(endpoint)
        let tailnet = try await runningNode(node)
        do {
            try await listSessions(tailnet, endpoint: base)
        } catch {
            await tailnet.close()
            throw error
        }
        await tailnet.close()
    }
}

struct Down: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Log the node out and close it.")

    @OptionGroup var node: NodeOptions

    func run() async throws {
        let tailnet = try await node.start()
        _ = await waitForState(tailnet, timeout: .seconds(20)) { $0.running || $0.needsLogin }
        do {
            try await tailnet.logout()
            print("logged out")
        } catch {
            print("logout: \(error.localizedDescription)")
        }
        await tailnet.close()
    }
}

struct TrikeTailnet: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "trike-tailnet",
        abstract: "Try Trike's in-process Tailscale node (tsnet + loopback SOCKS5) on the Mac.",
        subcommands: [Verify.self, Up.self, Status.self, Ping.self, Ls.self, Down.self]
    )
}

// main.swift is top-level code, where `TrikeTailnet.main()` resolves to the synchronous
// ParsableCommand overload; from inside an async function it resolves to the async one.
func runAsync() async { await TrikeTailnet.main() }
await runAsync()
