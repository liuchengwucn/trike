import Darwin
import SwiftUI
import TrikeClient
import TrikeSession
import UIKit
import UniformTypeIdentifiers

/// Settings → Diagnostics (`TRIKE_DEBUG_SCREEN=diagnostics`): the log's state, View
/// Report (the end of the report as it would be sent), Share Report, and Start Recording / Stop
/// and Share for problems that need reproducing.
struct DiagnosticsView: View {
    @Environment(AppModel.self) private var model
    @State private var metricsSummary: [String]?

    private var recorder: DiagnosticsRecorder { DiagnosticsRecorder.shared }

    var body: some View {
        Form {
            Section {
                LabeledContent("Log") {
                    if let until = recorder.until {
                        Text("Recording until \(until.formatted(date: .omitted, time: .shortened))")
                            .foregroundStyle(Tokens.Palette.amber)
                    } else {
                        Text("Last 6 hours")
                    }
                }
            } footer: {
                Text(
                    "Trike keeps the last 6 hours of its own log on this device. In a report, addresses and host names become <hidden>; titles, file names, what you type and what a terminal shows are never in it."
                )
            }
            Section {
                NavigationLink(value: SettingsView.Route.diagnosticsReport) {
                    Text("View Report")
                }
                // The same row while recording: only its label changes, so a share sheet it
                // presented stays up when the recording stops.
                ShareLink(items: reportFiles, preview: { $0.preview }) {
                    Label(
                        recorder.isRecording ? LocalizedStringKey("Stop and Share") : LocalizedStringKey("Share Report"),
                        systemImage: "square.and.arrow.up")
                }
                if recorder.isRecording {
                    Button("Stop Recording", role: .destructive) { recorder.stop() }
                } else {
                    Button("Start Recording") { recorder.start() }
                }
            } footer: {
                Text(
                    "Start Recording logs more detail while you reproduce a problem, for 30 minutes at most; then tap Stop and Share."
                )
            }
            Section {
                if let metricsSummary {
                    if metricsSummary.isEmpty {
                        Text("No crash or hang reports from iOS yet.")
                            .foregroundStyle(Tokens.Palette.muted)
                    }
                    ForEach(metricsSummary, id: \.self) { line in
                        Text(verbatim: line)
                            .font(Tokens.Font.mono)
                    }
                } else {
                    ProgressView()
                }
            } header: {
                Text("Crash and Hang Reports")
            } footer: {
                Text("From MetricKit, at most once a day. Shared with the report as a second file.")
            }
        }
        .navigationTitle("Diagnostics")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            metricsSummary = await Task.detached { MetricsStore.shared.summaryLines() }.value
        }
    }

    /// The report, and MetricKit's raw payloads when there are any. Built when shared.
    private var reportFiles: [ReportFile] {
        let stops = recorder.isRecording
        var files = [ReportFile(kind: .report, model: model, stopsRecording: stops)]
        if !(metricsSummary ?? []).isEmpty { files.append(ReportFile(kind: .metrics, model: model, stopsRecording: stops)) }
        return files
    }
}

/// View Report: the last `DiagnosticsReport.previewLines` lines of the report, exactly as Share
/// Report would send them.
struct ReportPreview: View {
    @Environment(AppModel.self) private var model
    @State private var lines: [String]?

    var body: some View {
        Group {
            if let lines {
                ScrollViewReader { proxy in
                    ScrollView {
                        Text(verbatim: lines.joined(separator: "\n"))
                            .font(Tokens.Font.mono)
                            .foregroundStyle(Tokens.Palette.ink)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(Tokens.Space.l)
                            .id("report")
                    }
                    .onAppear { proxy.scrollTo("report", anchor: .bottom) }
                }
            } else {
                ProgressView()
            }
        }
        .background(Tokens.Palette.surface)
        .navigationTitle("Report")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            let input = DiagnosticsReport.input(model: model)
            lines = await DiagnosticsReport.preview(input)
        }
    }
}

/// A file Share Report sends, made when the share sheet asks for it (so it holds the log up to
/// that moment). Stop and Share stops the recording first.
struct ReportFile: Transferable {
    enum Kind: Sendable { case report, metrics }

    let kind: Kind
    let model: AppModel
    let stopsRecording: Bool

    var preview: SharePreview<Image, Never> {
        switch kind {
        case .report: SharePreview("Trike Diagnostics Report", image: Image(systemName: "doc.text"))
        case .metrics: SharePreview("MetricKit Reports", image: Image(systemName: "doc.badge.gearshape"))
        }
    }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .plainText) { file in
            SentTransferredFile(try await file.make())
        }
        .exportingCondition { $0.kind == .report }
        FileRepresentation(exportedContentType: .json) { file in
            SentTransferredFile(try await file.make())
        }
        .exportingCondition { $0.kind == .metrics }
    }

    private func make() async throws -> URL {
        if stopsRecording { await DiagnosticsRecorder.shared.stop() }
        switch kind {
        case .report: return try await DiagnosticsReport.writeReport(DiagnosticsReport.input(model: model))
        case .metrics: return try await DiagnosticsReport.writeMetrics(DiagnosticsReport.input(model: model))
        }
    }
}

/// The diagnostics report: the app, the device, the hosts (by count, route and local tag; never
/// names or addresses) and their state, the built-in Tailscale's phase, MetricKit's summary, then
/// the log. Every line goes through `Redaction.redact` with the hosts' names and addresses and
/// the tailnet's names as extra words.
enum DiagnosticsReport {
    /// What View Report shows: the end of the report.
    static let previewLines = 200

    /// The report's opening lines and the words to hide, read on the main actor.
    struct Input: Sendable {
        let header: [String]
        let extra: [String]
    }

    @MainActor
    static func input(model: AppModel) -> Input {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        let tailnet = model.tailnet
        var header = [
            "Trike diagnostics report",
            "Created: \(LogTrim.timestamp(Date()))",
            "App: Trike \(version) (\(build))",
            "System: \(UIDevice.current.systemName) \(UIDevice.current.systemVersion)",
            "Device: \(deviceModel)",
            "Recording: " + (DiagnosticsRecorder.shared.until.map { "on, until \(LogTrim.timestamp($0))" } ?? "off"),
        ]
        let hosts = model.hosts
        let tailnetHosts = hosts.filter { $0.host.route == .tailnet }.count
        header.append("Hosts: \(hosts.count) (\(hosts.count - tailnetHosts) direct, \(tailnetHosts) through Tailscale)")
        header.append("Built-in Tailscale: " + (tailnet.enabled ? "on, \(tailnet.phase.logName)" : "off"))
        for host in hosts {
            var line = "Host \(host.logTag): \(host.host.route == .tailnet ? "tailnet" : "direct"), "
            switch host.connectionState {
            case .connecting: line += "connecting"
            case .online: line += "online"
            case .offline: line += "offline"
            case .disconnected: line += "disconnected by the user"
            }
            if host.isTemporary { line += ", temporary" }
            // The error's kind and codes only, never its text.
            if host.listFailure != nil { line += ", last error: \(host.listFailureSummary ?? "unknown")" }
            header.append(line)
        }

        var extra: [String] = []
        for host in hosts { extra += Redaction.words(name: host.host.name, address: host.host.address) }
        extra.append(tailnet.nodeName)
        if let state = tailnet.state {
            extra += [state.tailnet, state.selfName].compactMap { $0 }
            for peer in state.peers {
                extra.append(peer.name)
                extra.append(peer.dnsName.hasSuffix(".") ? String(peer.dnsName.dropLast()) : peer.dnsName)
            }
            extra += state.selfIPs
        }
        return Input(header: header, extra: extra)
    }

    /// The whole report's lines, redacted (the words compiled once for all of them).
    static func lines(_ input: Input) async -> [String] {
        let raw = await rawLines(input)
        return await Task.detached {
            let redact = Redaction.redactor(extra: input.extra)
            return raw.map(redact)
        }.value
    }

    /// The report's last `previewLines` lines, redacted (only those are).
    static func preview(_ input: Input) async -> [String] {
        let raw = await rawLines(input).suffix(previewLines)
        return await Task.detached {
            let redact = Redaction.redactor(extra: input.extra)
            return raw.map(redact)
        }.value
    }

    private static func rawLines(_ input: Input) async -> [String] {
        let log = await DiagnosticsLog.shared.lines()
        let metrics = await Task.detached { MetricsStore.shared.summaryLines() }.value
        var lines = input.header
        lines.append("")
        lines.append("MetricKit (crashes, hangs, disk writes, CPU, launches by day):")
        lines += metrics.isEmpty ? ["  none received"] : metrics.map { "  " + $0 }
        lines.append("")
        lines.append("Log (oldest first, times in UTC):")
        lines += log
        return lines
    }

    /// Writes the report as a text file in a fresh temporary folder; returns its URL.
    static func writeReport(_ input: Input) async throws -> URL {
        let text = await lines(input).joined(separator: "\n") + "\n"
        let url = try freshFolder().appendingPathComponent("Trike-Report-\(fileStamp()).txt")
        try Data(text.utf8).write(to: url, options: .atomic)
        TrikeLog.log("diagnostics", "report shared")
        return url
    }

    /// Writes MetricKit's saved payloads as one JSON file (an empty array when there are none),
    /// redacted like the report (at most `MetricsStore.maxBytes` of payloads).
    static func writeMetrics(_ input: Input) async throws -> URL {
        let text = await Task.detached {
            let json = MetricsStore.shared.rawJSON().map { String(decoding: $0, as: UTF8.self) } ?? "[]"
            return Redaction.redactor(extra: input.extra)(json)
        }.value
        let url = try freshFolder().appendingPathComponent("Trike-MetricKit-\(fileStamp()).json")
        try Data(text.utf8).write(to: url, options: .atomic)
        return url
    }

    /// `tmp/diagnostics/<uuid>`: each share gets its own, so the report and the MetricKit file
    /// (made at the same time) never remove each other; older ones are swept.
    private static func freshFolder() throws -> URL {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("diagnostics", isDirectory: true)
        if let old = try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey]) {
            for url in old {
                let created = (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
                if created < Date().addingTimeInterval(-3600) { try? files.removeItem(at: url) }
            }
        }
        let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private static func fileStamp() -> String {
        Date().formatted(Date.ISO8601FormatStyle(dateSeparator: .omitted, timeSeparator: .omitted, timeZone: .current))
            .replacingOccurrences(of: "T", with: "-").prefix(15).description
    }

    /// The hardware model ("iPhone17,3"); in the simulator, the simulated one.
    private static var deviceModel: String {
        if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] {
            return "\(simulated) (simulator)"
        }
        var system = utsname()
        uname(&system)
        return withUnsafeBytes(of: &system.machine) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}
