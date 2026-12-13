import ArgumentParser
import Foundation
import TrikeClient
import TrikeProtocol
import TrikeSession

/// Downloads one file from a terminal's machine (`terminal.download_begin` + rex.data.bytes.v1).
struct Get: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Download a file from a terminal's machine.")

    @OptionGroup var server: ServerOptions
    @Argument(help: "The session ID (session:<uuid>)") var session: String
    @Argument(help: "The terminal's block ID (block:<uuid>)") var block: String
    @Argument(help: "The file's path on that machine (absolute, or relative to the terminal's directory)")
    var remotePath: String
    @Option(help: "Where to write it (default: the file's name in the current directory)") var out: String?
    @Option(
        name: .customLong("if-none-match"),
        help: "A version from an earlier download: nothing is sent if the file is unchanged")
    var ifNoneMatch: String?

    func run() async throws {
        let endpoint = try server.serverEndpoint()
        let control = try await ControlClient.connect(to: endpoint, name: "trike-cli get")
        do {
            try await download(control: control, endpoint: endpoint)
        } catch {
            await control.close()
            if error is ExitCode { throw error }
            print("failed: \(FileTransfer.downloadReason(for: error))")
            throw ExitCode(1)
        }
        await control.close()
    }

    private func download(control: ControlClient, endpoint: ServerEndpoint) async throws {
        _ = try await control.call("session.attach", ["session_id": .string(session)])
        let (info, ticket) = try await FileTransfer.beginDownload(
            path: remotePath, ifNoneMatch: ifNoneMatch, sessionID: session, blockID: block, control: control)
        eprint("\(info.path): \(info.size) bytes, version \(info.version ?? "-")")
        guard let ticket else {
            print("not modified: version \(info.version ?? "-") is current")
            return
        }
        let destination = URL(fileURLWithPath: out ?? info.name)
        let name = info.name
        try await FileTransfer.stream(ticket: ticket, size: info.size, to: destination, endpoint: endpoint) {
            received, size in
            // Every 1 MiB and at the end.
            if received == size || received % (1024 * 1024) < Int64(FileTransfer.chunkSize), received > 0 {
                eprint("\(name): \(received)/\(size) bytes")
            }
        }
        print("done: \(destination.path) (\(info.size) bytes, version \(info.version ?? "-"))")
    }
}
