import Observation
import Synchronization
import SwiftUI
import TrikeClient
import TrikeProtocol
import TrikeSession
import UniformTypeIdentifiers

/// The file browser: the folders and files of a terminal's machine, from the terminal's
/// working directory. A sheet with its own navigation stack: a screen per folder (a path bar on top
/// to jump back up, ~ for home, hidden files on demand), and a tapped file downloads (over
/// rex.data.bytes.v1, into `DownloadCache`) and opens in Quick Look, with Share and Save to Files.
/// Every request goes through the host's shared control connection, attached to the session.
/// The changes view lives on the same stack: as the first screen (⋯ → View Changes)
/// or pushed from a folder, so its files open through the same download and preview.
struct FileBrowser: View {
    /// What the first screen shows.
    enum Start: Hashable {
        /// The terminal's working directory.
        case files
        /// The changes in the terminal's working directory.
        case changes
        /// A folder (absolute, as the Mac resolved it): a path tapped in the terminal.
        case folder(String)
        /// A file (absolute, as the Mac resolved it) in Quick Look, as soon as it is downloaded: a
        /// path tapped in the terminal, titled with `title` (the path as printed) and `line`.
        case file(path: String, title: String, line: Int?)
    }

    @State private var model: FileBrowserModel
    private let start: Start
    @Environment(\.dismiss) private var dismiss

    init(host: HostModel, sessionID: String, blockID: String, start: Start) {
        _model = State(initialValue: FileBrowserModel(host: host, sessionID: sessionID, blockID: blockID))
        self.start = start
    }

    var body: some View {
        @Bindable var model = model
        NavigationStack(path: $model.stack) {
            Group {
                if case .file(let path, let title, let line) = start {
                    TappedFileScreen(path: path, title: title, line: line)
                } else if let root = model.root {
                    // A jump from a folder's path bar past the first screen makes a folder of it.
                    if start == .changes, root.generation == 0 {
                        ChangesView(files: model, path: root.path)
                    } else {
                        DirectoryScreen(path: root.path, isRoot: true)
                            .id(root)
                    }
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Tokens.Palette.page)
                        .navigationTitle(start == .changes ? "Changes" : "Files")
                        .navigationBarTitleDisplayMode(.inline)
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .navigationDestination(for: FileRoute.self) { route in
                switch route {
                case .directory(let path):
                    DirectoryScreen(path: path, isRoot: false)
                case .preview(let file):
                    FilePreviewScreen(file: file)
                case .changes(let path):
                    ChangesView(files: model, path: path)
                case .diffs(let pages):
                    DiffView(pages: pages)
                case .commit(let page):
                    CommitView(page: page)
                }
            }
        }
        .environment(model)
        .safeAreaInset(edge: .bottom) { downloadBanner }
        .animation(.snappy, value: model.download)
        .alert(
            model.confirmation.map { String(localized: "Download \($0.sizeText)?") } ?? "",
            isPresented: Binding(get: { model.confirmation != nil }, set: { if !$0 { model.confirmation = nil } }),
            presenting: model.confirmation
        ) { confirmation in
            Button("Download") { model.confirm(confirmation) }
            Button("Cancel", role: .cancel) { model.confirmation = nil }
        } message: { confirmation in
            Text("\(confirmation.name) is large. Downloading it may take a while and uses space on this device.")
        }
        .task {
            switch start {
            case .files, .changes: await model.start(at: nil)
            case .folder(let path): await model.start(at: path)
            case .file: break  // no folder: `TappedFileScreen` downloads the file
            }
        }
        .onDisappear { model.stop() }
        .presentationDragIndicator(.visible)
        .presentationBackground(Tokens.Palette.page)
        .modifier(ChangesSheetSizing(page: start == .changes))
    }

    /// The download under way or just failed, floating over the list's bottom.
    @ViewBuilder private var downloadBanner: some View {
        if let download = model.download {
            Group {
                switch download.phase {
                case .opening:
                    BannerCapsule(
                        text: String(localized: "Opening \(download.name)…"), systemImage: "arrow.down.circle.fill",
                        tint: Tokens.Palette.accent, action: (String(localized: "Cancel"), model.cancelDownload))
                case .receiving(let received, let total):
                    let fraction = Double(AppModel.percent(received, of: total)) / 100
                    BannerCapsule(
                        text: String(
                            localized:
                                "Downloading \(download.name) · \(fraction.formatted(.percent.precision(.fractionLength(0))))"
                        ),
                        systemImage: "arrow.down.circle.fill", tint: Tokens.Palette.accent,
                        action: (String(localized: "Cancel"), model.cancelDownload))
                case .failed(let reason):
                    BannerCapsule(
                        text: String(localized: "Download failed — \(UploadPill.localized(reason))"),
                        systemImage: "exclamationmark.triangle.fill", tint: Tokens.Palette.danger,
                        action: (String(localized: "Retry"), model.retryDownload), close: model.dismissDownload)
                }
            }
            .padding(.horizontal, Tokens.Space.l)
            .padding(.bottom, Tokens.Space.s)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

/// On iPad, the changes view opens in a page sheet (diffs want the width); the file browser keeps
/// the form sheet.
private struct ChangesSheetSizing: ViewModifier {
    let page: Bool

    func body(content: Content) -> some View {
        if page {
            content.presentationSizing(.page)
        } else {
            content
        }
    }
}

/// A screen on the browser's stack.
enum FileRoute: Hashable {
    case directory(String)
    case preview(URL)
    /// The changes in a folder (`ChangesView`).
    case changes(String)
    /// A file's diff, paged through its group (`DiffView`).
    case diffs(DiffPages)
    /// A commit's files (`CommitView`).
    case commit(CommitPage)
}

/// The browser's state: where it starts, its stack, the hidden-files switch, and the one download
/// it runs at a time.
@MainActor
@Observable
final class FileBrowserModel {
    /// The first screen's folder: nil = the Mac's default (the terminal's working directory).
    struct Root: Hashable {
        let path: String?
        /// Bumped when the user jumps up past the first screen: the screen is made anew.
        let generation: Int
    }

    /// A download, as its banner shows it.
    struct Download: Equatable {
        enum Phase: Equatable {
            case opening
            case receiving(Int64, Int64)
            case failed(String)
        }

        /// This download alone: a late progress report of an earlier one changes nothing.
        let id = UUID()
        let path: String
        let name: String
        var phase: Phase
    }

    /// A file over `confirmSize` waits for a yes; its ticket is used if it is still fresh.
    struct Confirmation: Equatable {
        let path: String
        let name: String
        let size: Int64
        let ticket: String
        let version: String?
        /// When the ticket is too old to use (`expires_in_ms` from its issue, less `ticketMargin`).
        let usableUntil: ContinuousClock.Instant

        var sizeText: String { size.formatted(.byteCount(style: .file)) }
    }

    /// 50 MB: larger files ask first.
    static let confirmSize: Int64 = 50 * 1000 * 1000
    /// A ticket this close to its expiry (`expires_in_ms`) is asked for again rather than risked.
    static let ticketMargin: Duration = .seconds(10)

    let host: HostModel
    let sessionID: String
    let blockID: String

    private(set) var root: Root?
    var stack: [FileRoute] = []
    var showHidden = false
    /// The user's home on the Mac (from the latest listing).
    private(set) var home: String?
    /// The folder the first screen shows, as the Mac resolved it.
    var rootPath: String?
    private(set) var download: Download?
    var confirmation: Confirmation?
    /// The file the browser was opened for (`Start.file`): shown in place once downloaded
    /// (`shownFile`) rather than pushed.
    private(set) var tappedFile: String?
    private(set) var shownFile: URL?
    /// Opened at a tapped folder (`Start.folder`): the folders' path bars offer Copy Path.
    private(set) var offersCopyPath = false

    @ObservationIgnored private var downloadTask: Task<Void, Never>?

    init(host: HostModel, sessionID: String, blockID: String) {
        self.host = host
        self.sessionID = sessionID
        self.blockID = blockID
    }

    /// Finds the first folder: `folder` when given, else the terminal's working directory as Rex
    /// has it now, else as the lists last had it, else the Mac's default.
    func start(at folder: String?) async {
        guard root == nil else { return }
        if let folder {
            offersCopyPath = true
            root = Root(path: folder, generation: 0)
            return
        }
        var path: String?
        #if DEBUG
            path = DebugLaunch.current.filesPath
            if ChangesFixture.isActive {
                root = Root(path: ChangesFixture.root, generation: 0)
                return
            }
        #endif
        if path == nil {
            path = await currentDirectory() ?? host.block(blockID)?.pwd
        }
        root = Root(path: path, generation: 0)
    }

    private func currentDirectory() async -> String? {
        guard let (control, _) = try? await host.uploadRoute(sessionID: sessionID) else { return nil }
        let result = try? await control.blockRequest(
            sessionID: sessionID, blockID: blockID, method: FileTransfer.pwd, args: [:])
        return result.flatMap(FileTransfer.pwdPath)
    }

    /// The sheet went away: the download stops.
    func stop() {
        downloadTask?.cancel()
        downloadTask = nil
    }

    func list(_ path: String?) async throws -> DirListing {
        let (control, _) = try await host.uploadRoute(sessionID: sessionID)
        let listing = try await FileTransfer.list(path: path, sessionID: sessionID, blockID: blockID, control: control)
        if !listing.home.isEmpty { home = listing.home }
        return listing
    }

    // MARK: navigation

    /// The folder on top of the stack.
    var currentPath: String? {
        for route in stack.reversed() {
            if case .directory(let path) = route { return path }
        }
        return rootPath
    }

    /// The path bar's jump: back to a screen that shows `path`, else a new first screen there.
    func jump(to path: String) {
        if let index = stack.lastIndex(of: .directory(path)) {
            stack.removeSubrange((index + 1)...)
        } else if path == rootPath {
            stack.removeAll()
        } else {
            stack.removeAll()
            rootPath = nil
            root = Root(path: path, generation: (root?.generation ?? 0) + 1)
        }
    }

    func goHome() {
        guard let home, currentPath != home else { return }
        stack.append(.directory(home))
    }

    // MARK: downloads

    /// Opens a file: the cached copy if the Mac says it is current, else a download (after a yes
    /// for a large file), then Quick Look.
    func open(_ path: String, name: String) {
        if download.map({ if case .failed = $0.phase { false } else { true } }) == true { return }
        downloadTask?.cancel()
        let download = Download(path: path, name: name, phase: .opening)
        self.download = download
        downloadTask = Task { await fetch(path, name: name, id: download.id, ticket: nil) }
    }

    /// Downloads the tapped file (once), to be shown in place (`shownFile`).
    func openTapped(_ path: String) {
        guard tappedFile == nil else { return }
        tappedFile = path
        open(path, name: (path as NSString).lastPathComponent)
    }

    func confirm(_ confirmation: Confirmation) {
        self.confirmation = nil
        let download = Download(path: confirmation.path, name: confirmation.name, phase: .opening)
        self.download = download
        let fresh = ContinuousClock.now < confirmation.usableUntil
        let ticket = fresh ? (confirmation.ticket, confirmation.size, confirmation.version) : nil
        downloadTask = Task {
            await fetch(confirmation.path, name: confirmation.name, id: download.id, ticket: ticket, confirmed: true)
        }
    }

    func cancelDownload() {
        downloadTask?.cancel()
        downloadTask = nil
        download = nil
    }

    func retryDownload() {
        guard let download else { return }
        self.download = nil
        open(download.path, name: download.name)
    }

    func dismissDownload() {
        download = nil
    }

    /// One file: `download_begin` (with the cached version), then the stream into the cache.
    /// `ticket`: one already issued (a confirmed large file), with its size and version.
    private func fetch(
        _ path: String, name: String, id: UUID, ticket issued: (String, Int64, String?)?, confirmed: Bool = false
    ) async {
        let cache = DownloadCache.shared
        do {
            let (control, endpoint) = try await host.uploadRoute(sessionID: sessionID)
            let ticket: String
            let size: Int64
            let version: String?
            if let issued {
                ticket = issued.0
                size = issued.1
                version = issued.2
            } else {
                let cached = await cache.entry(host: host.id, path: path)
                var begun = try await FileTransfer.beginDownload(
                    path: path, ifNoneMatch: cached?.version, sessionID: sessionID, blockID: blockID, control: control)
                if begun.info.notModified {
                    if let cached {
                        await cache.touch(host: host.id, path: path)
                        try Task.checkCancellation()
                        show(cached.file, of: id)
                        return
                    }
                    // The copy went (the cache was trimmed meanwhile): the whole file, then.
                    begun = try await FileTransfer.beginDownload(
                        path: path, ifNoneMatch: nil, sessionID: sessionID, blockID: blockID, control: control)
                }
                guard let given = begun.ticket else { throw ProtocolViolation("download_begin returned no ticket") }
                ticket = given
                size = begun.info.size
                version = begun.info.version
                if size > Self.confirmSize, !confirmed {
                    try Task.checkCancellation()
                    download = nil
                    confirmation = Confirmation(
                        path: path, name: begun.info.name, size: size, ticket: ticket, version: version,
                        usableUntil: .now + begun.info.expiresIn - Self.ticketMargin)
                    return
                }
            }
            let destination = await cache.destination(host: host.id, path: path, name: name)
            // The old copy's sidecar goes before its file is replaced; the new one comes after.
            await cache.forget(host: host.id, path: path)
            try Task.checkCancellation()
            setPhase(.receiving(0, size), of: id)
            let relay = ProgressRelay { [weak self] received, total in
                self?.setPhase(.receiving(received, total), of: id)
            }
            try await FileTransfer.stream(ticket: ticket, size: size, to: destination, endpoint: endpoint) {
                relay.report($0, $1)
            }
            await cache.record(host: host.id, path: path, file: destination, version: version, size: size)
            try Task.checkCancellation()
            show(destination, of: id)
        } catch {
            guard !Task.isCancelled, !(error is CancellationError) else { return }
            setPhase(.failed(FileTransfer.downloadReason(for: error)), of: id)
        }
    }

    /// The banner's state, if `id` is still the download it shows.
    private func setPhase(_ phase: Download.Phase, of id: UUID) {
        guard download?.id == id else { return }
        download?.phase = phase
    }

    private func show(_ file: URL, of id: UUID) {
        guard let shown = download, shown.id == id else { return }
        download = nil
        if shown.path == tappedFile, shownFile == nil {
            shownFile = file
        } else {
            stack.append(.preview(file))
        }
    }

    /// `name` in `folder`.
    nonisolated static func join(_ folder: String, _ name: String) -> String {
        folder.hasSuffix("/") ? folder + name : folder + "/" + name
    }

    #if DEBUG
        @ObservationIgnored private var debugDone = false

        /// `TRIKE_DEBUG_FILES_OPEN` / `TRIKE_DEBUG_FILES_PROGRESS`, once the first folder is listed.
        func debugAfterFirstListing(_ listing: DirListing) {
            guard !debugDone else { return }
            debugDone = true
            if DebugLaunch.current.filesProgress {
                download = Download(path: "debug:", name: "Screenshot 2026-12-13.png", phase: .receiving(45, 100))
            } else if let name = DebugLaunch.current.filesOpen {
                open(Self.join(listing.path, name), name: name)
            }
        }
    #endif
}

/// Hands a download's progress to the main actor once per percent (the stream reports every
/// message).
private final class ProgressRelay: Sendable {
    private let last = Mutex(-1)
    private let apply: @MainActor @Sendable (Int64, Int64) -> Void

    init(apply: @escaping @MainActor @Sendable (Int64, Int64) -> Void) {
        self.apply = apply
    }

    func report(_ received: Int64, _ total: Int64) {
        let percent = total > 0 ? Int(received * 100 / total) : 100
        let changed = last.withLock { last -> Bool in
            guard percent != last else { return false }
            last = percent
            return true
        }
        guard changed else { return }
        let apply = self.apply
        Task { @MainActor in apply(received, total) }
    }
}

// MARK: - A tapped file

/// The file a path tapped in the terminal named (`Start.file`): downloaded at once (the banner
/// shows the progress; a large file asks first), then shown in Quick Look in place. Titled with the
/// path as printed and the line after it, since Quick Look cannot go to a line.
private struct TappedFileScreen: View {
    let path: String
    let title: String
    let line: Int?

    @Environment(FileBrowserModel.self) private var model

    var body: some View {
        if let file = model.shownFile {
            FilePreviewScreen(file: file, title: title, subtitle: subtitle, copyPath: path)
        } else {
            Group {
                // Opening or receiving, or the large-file question up; a failed download shows
                // its banner (with Retry) over the Open button.
                if model.download?.isActive == true || model.confirmation != nil {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    // The large-file question was answered No, or the download failed.
                    ContentUnavailableView {
                        Label {
                            Text(verbatim: (path as NSString).lastPathComponent)
                        } icon: {
                            Image(systemName: "doc")
                        }
                    } actions: {
                        Button("Open") { model.open(path, name: (path as NSString).lastPathComponent) }
                            .buttonStyle(.bordered)
                    }
                }
            }
            .background(Tokens.Palette.page)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    FileTitle(title: title, subtitle: subtitle)
                }
            }
            .task { model.openTapped(path) }
        }
    }

    private var subtitle: String? { line.map { String(localized: "Line \($0)") } }
}

// MARK: - A folder

/// One folder: the path bar, then its entries (folders first); the Mac's refusals and failures as
/// empty states.
private struct DirectoryScreen: View {
    /// nil: the Mac's default folder (the first screen only).
    let path: String?
    let isRoot: Bool

    @Environment(FileBrowserModel.self) private var model
    @State private var listing: DirListing?
    @State private var failure: String?

    var body: some View {
        content
            .background(Tokens.Palette.page)
            .safeAreaInset(edge: .top, spacing: 0) {
                if let shown = listing?.path ?? path {
                    PathBar(path: shown, home: model.home, jump: model.jump(to:), copyable: model.offersCopyPath)
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        if let shown = listing?.path { model.stack.append(.changes(shown)) }
                    } label: {
                        Label("Changes", systemImage: "arrow.triangle.branch")
                    }
                    .disabled(listing?.isOK != true)
                    Button {
                        model.goHome()
                    } label: {
                        Label("Home Folder", systemImage: "house")
                    }
                    .disabled(model.home == nil || model.currentPath == model.home)
                    Button {
                        withAnimation(.snappy) { model.showHidden.toggle() }
                    } label: {
                        Label(
                            model.showHidden ? "Hide Hidden Files" : "Show Hidden Files",
                            systemImage: model.showHidden ? "eye" : "eye.slash")
                    }
                }
            }
            .task { await load() }
    }

    private var title: String {
        guard let shown = listing?.path ?? path else { return String(localized: "Files") }
        if shown == model.home { return "~" }
        let last = (shown as NSString).lastPathComponent
        return last.isEmpty ? "/" : last
    }

    @ViewBuilder private var content: some View {
        if let failure {
            ContentUnavailableView {
                Label("Couldn't Load Folder", systemImage: "exclamationmark.triangle")
            } description: {
                Text(UploadPill.localized(failure))
            } actions: {
                Button("Try Again") { Task { await load() } }
                    .buttonStyle(.bordered)
            }
        } else if let listing {
            if !listing.isOK {
                refusal(listing)
            } else {
                entries(listing)
            }
        } else {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder private func refusal(_ listing: DirListing) -> some View {
        switch listing.status {
        case "missing":
            ContentUnavailableView {
                Label("Folder Not Found", systemImage: "questionmark.folder")
            } description: {
                Text("It may have been moved or deleted on the Mac.")
            } actions: {
                homeAction
            }
        case "denied":
            ContentUnavailableView {
                Label("No Access", systemImage: "lock")
            } description: {
                Text("The Mac doesn't allow reading this folder.")
            } actions: {
                homeAction
            }
        case "not_dir":
            ContentUnavailableView {
                Label("Not a Folder", systemImage: "doc")
            } description: {
                Text("This path is a file, not a folder.")
            } actions: {
                homeAction
            }
        default:
            ContentUnavailableView {
                Label("Couldn't Load Folder", systemImage: "exclamationmark.triangle")
            } description: {
                Text(verbatim: listing.status)
            }
        }
    }

    /// Somewhere to go from a folder that cannot be shown.
    @ViewBuilder private var homeAction: some View {
        if let home = model.home, home != (listing?.path ?? path) {
            Button {
                model.goHome()
            } label: {
                Label("Home Folder", systemImage: "house")
            }
            .buttonStyle(.bordered)
        }
    }

    private func entries(_ listing: DirListing) -> some View {
        let shown = model.showHidden ? listing.entries : listing.entries.filter { !$0.name.hasPrefix(".") }
        let hiddenCount = listing.entries.count - shown.count
        return List {
            Section {
                ForEach(shown, id: \.name) { entry in
                    row(entry, in: listing.path)
                }
            } footer: {
                if listing.truncated {
                    Text("Only the first \(FileTransfer.listLimit) items are shown.")
                        .font(Tokens.Font.detail)
                        .foregroundStyle(Tokens.Palette.muted)
                }
            }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(.compact)
        .contentMargins(.top, Tokens.Space.m, for: .scrollContent)
        .scrollContentBackground(.hidden)
        .environment(\.defaultMinListRowHeight, Tokens.Size.touch)
        .overlay {
            if shown.isEmpty {
                ContentUnavailableView {
                    Label("Empty Folder", systemImage: "folder")
                } description: {
                    if hiddenCount > 0 {
                        Text("Only hidden files are here.")
                    }
                } actions: {
                    if hiddenCount > 0 {
                        Button("Show Hidden Files") { withAnimation(.snappy) { model.showHidden = true } }
                            .buttonStyle(.bordered)
                    }
                }
            }
        }
        .refreshable { await load() }
    }

    @ViewBuilder private func row(_ entry: DirEntry, in folder: String) -> some View {
        let full = FileBrowserModel.join(folder, entry.name)
        if entry.isDirectory {
            NavigationLink(value: FileRoute.directory(full)) {
                EntryRow(entry: entry, busy: false)
            }
        } else {
            Button {
                model.open(full, name: entry.name)
            } label: {
                EntryRow(entry: entry, busy: model.download.map { $0.path == full && $0.isActive } ?? false)
            }
            .buttonStyle(.plain)
        }
    }

    private func load() async {
        do {
            let result = try await model.list(path)
            failure = nil
            listing = result
            if isRoot {
                model.rootPath = result.path
                #if DEBUG
                    model.debugAfterFirstListing(result)
                #endif
            }
        } catch is CancellationError {
        } catch {
            failure = FileTransfer.downloadReason(for: error)
        }
    }

}

extension FileBrowserModel.Download {
    /// Opening or receiving (not failed).
    var isActive: Bool {
        if case .failed = phase { return false }
        return true
    }
}

/// An entry: a folder or a kind-of-file symbol, the name, and a link mark for a symlink.
private struct EntryRow: View {
    let entry: DirEntry
    let busy: Bool

    var body: some View {
        HStack(spacing: Tokens.Space.m) {
            Image(systemName: entry.isDirectory ? "folder.fill" : Self.symbol(for: entry.name))
                .font(Tokens.Font.body)
                .foregroundStyle(entry.isDirectory ? Tokens.Palette.accent : Tokens.Palette.muted)
                .frame(width: Tokens.Size.smallTile)
                .accessibilityHidden(true)
            Text(entry.name)
                .font(Tokens.Font.body)
                .foregroundStyle(entry.name.hasPrefix(".") ? Tokens.Palette.muted : Tokens.Palette.ink)
                .lineLimit(1)
                .truncationMode(.middle)
            if entry.isSymlink {
                Image(systemName: "arrow.turn.up.right")
                    .font(Tokens.Font.detail)
                    .foregroundStyle(Tokens.Palette.muted)
                    .accessibilityLabel(Text("Link"))
            }
            Spacer(minLength: 0)
            if busy {
                ProgressView()
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(entry.isDirectory ? [] : .isButton)
    }

    /// A symbol for the file's kind, by its extension.
    static func symbol(for name: String) -> String {
        let ext = (name as NSString).pathExtension
        guard !ext.isEmpty, let type = UTType(filenameExtension: ext) else { return "doc" }
        if type.conforms(to: .image) { return "photo" }
        if type.conforms(to: .pdf) { return "doc.richtext" }
        if type.conforms(to: .audiovisualContent) || type.conforms(to: .movie) {
            return type.conforms(to: .audio) ? "waveform" : "film"
        }
        if type.conforms(to: .audio) { return "waveform" }
        // MacBinary claims `.bin`, which is mostly anything but an archive.
        if type.conforms(to: .archive), ext.lowercased() != "bin" { return "doc.zipper" }
        if type.conforms(to: .sourceCode) || type.conforms(to: .script) { return "chevron.left.forwardslash.chevron.right" }
        if type.conforms(to: .text) { return "doc.text" }
        return "doc"
    }
}

/// The folder's path as a row of steps (/ for the top, ~ for home): tap one to go back up to it.
private struct PathBar: View {
    let path: String
    let home: String?
    let jump: (String) -> Void
    /// Copy Path at the bar's end (a folder opened from a tapped path).
    var copyable = false

    private struct Step: Identifiable {
        let title: String
        let path: String
        var id: String { path }
    }

    private var steps: [Step] {
        var steps: [Step] = []
        var rest = Substring(path)
        var prefix = ""
        steps.append(Step(title: "/", path: "/"))
        if let home, !home.isEmpty, home != "/", path == home || path.hasPrefix(home + "/") {
            steps.append(Step(title: "~", path: home))
            prefix = home
            rest = path.dropFirst(home.count)
        }
        for component in rest.split(separator: "/") {
            prefix += "/" + component
            steps.append(Step(title: String(component), path: prefix))
        }
        return steps
    }

    var body: some View {
        let steps = steps
        HStack(spacing: 0) {
            trail(steps)
            if copyable {
                CopyPathButton(path: path)
                    .labelStyle(.iconOnly)
                    .font(Tokens.Font.body)
                    .padding(.horizontal, Tokens.Space.m)
                    .frame(minHeight: Tokens.Size.touch)
            }
        }
        .background(Tokens.Palette.page)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Tokens.Palette.line)
                .frame(height: Tokens.Size.hairline)
        }
    }

    private func trail(_ steps: [Step]) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Tokens.Space.xs) {
                    ForEach(Array(steps.enumerated()), id: \.element.id) { index, step in
                        if index > 0 {
                            Image(systemName: "chevron.compact.right")
                                .font(Tokens.Font.detail)
                                .foregroundStyle(Tokens.Palette.muted)
                                .accessibilityHidden(true)
                        }
                        let current = index == steps.count - 1
                        Button {
                            jump(step.path)
                        } label: {
                            Text(verbatim: step.title)
                                .font(current ? Tokens.Font.mono.weight(.semibold) : Tokens.Font.mono)
                                .foregroundStyle(current ? Tokens.Palette.ink : Tokens.Palette.accent)
                                .lineLimit(1)
                                .padding(.horizontal, Tokens.Space.s)
                                .frame(minHeight: Tokens.Size.touch)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .allowsHitTesting(!current)
                        .accessibilityAddTraits(current ? .isSelected : [])
                        .accessibilityLabel(Text(verbatim: step.title == "~" ? String(localized: "Home Folder") : step.title))
                        .id(step.id)
                    }
                }
                .padding(.horizontal, Tokens.Space.s)
            }
            .onAppear { proxy.scrollTo(steps.last?.id, anchor: .trailing) }
            .onChange(of: path) { proxy.scrollTo(steps.last?.id, anchor: .trailing) }
        }
    }
}
