import ArgumentParser
import Foundation
import TrikeClient
import TrikeProtocol

@main
struct TrikeCLI: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "trike-cli",
        abstract: "Rex protocol tools for Trike.",
        subcommands: [Ls.self, Record.self, Replay.self, MirrorCommand.self, Smoke.self, Watch.self, Put.self, Get.self, Forward.self, Changes.self]
    )
}

struct ServerOptions: ParsableArguments {
    @Option(help: "Rex server as ws://host:port or wss://host[:port]; the default is the local relay")
    var endpoint = ServerEndpoint.defaultLocalRelay

    func serverEndpoint() throws -> ServerEndpoint { try ServerEndpoint(endpoint) }
}

struct Ls: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "List sessions and their blocks.")

    @OptionGroup var server: ServerOptions

    func run() async throws {
        let control = try await ControlClient.connect(to: try server.serverEndpoint())
        do {
            print("api_revision \(control.apiRevision)")
            let boot = try await control.call("session.bootstrap", ["event_scope": "session", "attach_session_ids": []])
            for session in boot["attach_all"]?["sessions"]?.arrayValue ?? [] {
                let id = session["session_id"]?.stringValue ?? "?"
                print("\(id)  '\(session["label"]?.stringValue ?? "")'")
                let view = try await control.call("session.view", ["session_id": .string(id)])
                for block in blocks(inView: view) {
                    let blockID = block["block_id"]?.stringValue ?? "?"
                    let creator = block["creator_name"]?.stringValue ?? "?"
                    let label = block["label"]?.stringValue ?? ""
                    let owner = block["owner"]?.stringValue ?? "-"
                    print("    \(blockID)  \(creator)  '\(label)'  owner=\(owner)")
                }
            }
        } catch {
            await control.close()
            throw error
        }
        await control.close()
    }
}

actor StreamRecorder {
    private(set) var bytes: [UInt8] = []
    private(set) var frames: [Int] = []

    func append(_ chunk: [UInt8]) {
        bytes += chunk
        frames.append(chunk.count)
    }
}

func rexVersion() -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["rex", "version"]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    do {
        try process.run()
        process.waitUntilExit()
    } catch {
        return "unknown"
    }
    let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    return output.split(separator: "\n").first.map(String.init) ?? "unknown"
}

func prettyJSON<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(value) + Data("\n".utf8)
}

struct Record: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Record a terminal stream as a fixture.")

    @OptionGroup var server: ServerOptions
    @Option var session: String
    @Option var block: String
    @Option(help: "Path prefix, e.g. ../fixtures/terminal-stream/shell-basic") var out: String
    @Option var seconds: Double = 8
    @Option(name: .customLong("drop-after"), help: "Drop the connection after N seconds and RESUME")
    var dropAfter: Double?
    @Option(help: "What happened in the terminal while recording") var note = ""

    func run() async throws {
        let endpoint = try server.serverEndpoint()
        let control = try await ControlClient.connect(to: endpoint)
        let boot = try await control.bootstrap(sessionID: session)
        let data = try await openTerminalStream(
            control: control, endpoint: endpoint, sessionID: session, blockID: block,
            ticket: ControlClient.ticket(in: boot, blockID: block))
        guard let nonce = await data.welcome?.nonce else { throw ProtocolViolation("no WELCOME") }
        let recorder = StreamRecorder()
        let start = ContinuousClock.now
        eprint("recording \(seconds)s from \(block)")

        func startPump() -> Task<Void, Error> {
            Task {
                while let chunk = try await data.receive() { await recorder.append(chunk) }
            }
        }

        var pump = startPump()
        var resumeOffsets: [Int] = []
        if let dropAfter {
            try await Task.sleep(until: start + .seconds(dropAfter), clock: .continuous)
            await data.drop()
            try await pump.value  // the old connection's receive has returned: the count is final
            if await data.lastDrainCutOff {
                eprint("warning: the drain was cut off before the server's close; the RESUME count may be short")
            }
            let offset = await recorder.bytes.count
            resumeOffsets.append(offset)
            try await data.resume()
            eprint("resumed at stream offset \(offset)")
            pump = startPump()
        }
        try await Task.sleep(until: start + .seconds(seconds), clock: .continuous)
        await data.close()
        try await pump.value
        eprint("data connection: \(await data.closeInfo)")
        await control.close()

        let bytes = await recorder.bytes
        let meta = RecordingMeta(
            rexVersion: rexVersion(), apiRevision: control.apiRevision, nonce: String(nonce),
            frames: await recorder.frames, resumeOffsets: resumeOffsets, note: note,
            recordedAt: Date().ISO8601Format())
        let outURL = URL(fileURLWithPath: out)
        try FileManager.default.createDirectory(
            at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(bytes).write(to: URL(fileURLWithPath: out + ".bin"))
        try prettyJSON(meta).write(to: URL(fileURLWithPath: out + ".meta.json"))
        eprint("wrote \(out).bin (\(bytes.count) bytes, \(meta.frames.count) messages)")
        if bytes.count > 1_000_000 { eprint("warning: fixture is over 1 MB; record a shorter or quieter run") }
    }
}

struct Replay: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Parse a recorded stream.")

    @Argument(help: "Path to <name>.bin (the .bin suffix is optional)") var bin: String
    @Flag(name: .customLong("emit-expected"), help: "Write <name>.expected.json") var emitExpected = false
    @Flag(help: "Write the VT output to stdout") var render = false
    @Flag(help: "Overwrite an existing expected file") var force = false

    func validate() throws {
        if emitExpected && render { throw ValidationError("choose either --emit-expected or --render") }
        if force && !emitExpected { throw ValidationError("--force only applies to --emit-expected") }
    }

    func run() throws {
        let stem = bin.hasSuffix(".bin") ? String(bin.dropLast(4)) : bin
        let meta = try JSONDecoder().decode(
            RecordingMeta.self, from: Data(contentsOf: URL(fileURLWithPath: stem + ".meta.json")))
        guard let nonce = UInt64(meta.nonce) else { throw ValidationError("bad nonce in \(stem).meta.json") }
        let data = [UInt8](try Data(contentsOf: URL(fileURLWithPath: stem + ".bin")))
        let (events, buffered) = try parseChunks(nonce: nonce, data: data, sizes: meta.frames)

        if emitExpected {
            guard buffered == 0 else {
                throw ValidationError(
                    "\(stem).bin ends inside a Rex message (\(buffered) bytes held by the parser); "
                        + "record again instead of saving it as a golden file")
            }
            let path = stem + ".expected.json"
            if FileManager.default.fileExists(atPath: path) && !force {
                throw ValidationError("\(path) exists; pass --force to overwrite")
            }
            try prettyJSON(summarize(events)).write(to: URL(fileURLWithPath: path))
            print("wrote \(path)")
        } else if render {
            for case .vt(_, let bytes) in events { FileHandle.standardOutput.write(Data(bytes)) }
        } else {
            for item in summarize(events) {
                let offset = String(item.offset).leftPadded(to: 10)
                if item.type == "message" {
                    print("\(offset)  message   \(item.payload?.compactJSON ?? "null")")
                } else {
                    print("\(offset)  \(item.type.padding(toLength: 9, withPad: " ", startingAt: 0)) \(item.length ?? 0) bytes")
                }
            }
            print("\(String().leftPadded(to: 10))  buffered  \(buffered) bytes still held by the parser")
        }
    }
}

extension String {
    func leftPadded(to width: Int) -> String {
        count >= width ? self : String(repeating: " ", count: width - count) + self
    }
}
