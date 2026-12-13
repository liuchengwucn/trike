import ArgumentParser
import Foundation
import Synchronization
import TrikeClient
import TrikeProtocol
import TrikeSession

/// Uploads files into a terminal (`terminal.upload_begin` + rex.data.bytes.v1); once the batch has
/// arrived, the terminal types their paths on the Mac as a paste.
struct Put: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Upload files into a terminal; it types their paths once all have arrived.")

    @OptionGroup var server: ServerOptions
    @Argument(help: "The session ID (session:<uuid>)") var session: String
    @Argument(help: "The terminal's block ID (block:<uuid>)") var block: String
    @Argument(help: "The files to upload, in the order their paths are typed") var files: [String]
    @Option(
        name: .customLong("declare-count"),
        help: ArgumentHelp(
            "Experiment: declare a batch of this many files, reserve them all, but send only the files given "
                + "(the other tickets expire unused)", visibility: .hidden))
    var declareCount: Int?

    func run() async throws {
        let items = try files.map { try UploadItem.file(URL(fileURLWithPath: $0)) }
        let endpoint = try server.serverEndpoint()
        let control = try await ControlClient.connect(to: endpoint, name: "trike-cli put")
        if let declareCount {
            do {
                try await partialBatch(items, declared: declareCount, control: control, endpoint: endpoint)
            } catch {
                await control.close()
                throw error
            }
            await control.close()
            return
        }
        let outcome = Mutex<UploadProgress?>(nil)
        do {
            _ = try await control.call("session.attach", ["session_id": .string(session)])
            let names = items.map(\.name)
            await FileTransfer.upload(
                items, sessionID: session, blockID: block, control: control, endpoint: endpoint
            ) { progress in
                switch progress {
                case .sending(let index, let sent, let total):
                    let percent = total > 0 ? Int(sent * 100 / total) : 100
                    eprint("\(index + 1)/\(names.count) \(names[index]): \(sent)/\(total) bytes (\(percent)%)")
                case .done, .unconfirmed, .failed:
                    outcome.withLock { $0 = progress }
                }
            }
        } catch {
            await control.close()
            throw error
        }
        await control.close()
        switch outcome.withLock({ $0 }) {
        case .done?:
            print("done: \(items.count) file(s) arrived")
        case .unconfirmed(let reason)?:
            print("unconfirmed: \(reason)")
            throw ExitCode(2)
        case .failed(let reason)?:
            print("failed: \(reason)")
            throw ExitCode(1)
        default:
            print("failed: no outcome")
            throw ExitCode(1)
        }
    }

    /// Reserves `declared` files in one batch and sends only `items` (the first indices): what Rex
    /// does with a batch whose last members never arrive.
    private func partialBatch(_ items: [UploadItem], declared: Int, control: ControlClient, endpoint: ServerEndpoint)
        async throws
    {
        _ = try await control.call("session.attach", ["session_id": .string(session)])
        let batch = UUID().uuidString.lowercased()
        var tickets: [String] = []
        for index in 0..<declared {
            let item = index < items.count ? items[index] : nil
            let args: JSONValue = [
                "ref": .string("upload:\(UUID().uuidString.lowercased())"),
                "name": .string(item?.name ?? "never-sent-\(index).txt"),
                "size": .number(Double(item?.size ?? 1)),
                "batch": .string(batch), "count": .int(declared), "index": .int(index),
            ]
            let result = try await control.blockCall(
                sessionID: session, blockID: block, method: FileTransfer.uploadBegin, args: args)
            tickets.append(result["ticket"]?.stringValue ?? "")
            eprint("reserved \(index + 1)/\(declared), ticket expires in \(result["expires_in_ms"]?.intValue ?? -1) ms")
        }
        for (index, item) in items.enumerated() {
            let stream = BytesClient(endpoint: endpoint)
            try await stream.open(ticket: tickets[index])
            try await stream.send(try Data(contentsOf: item.file))
            try await stream.finish()
            eprint("sent \(item.name): close \(await stream.waitForClose(timeout: .seconds(30)))")
        }
    }
}
