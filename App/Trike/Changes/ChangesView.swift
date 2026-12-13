import SwiftUI
import TrikeSession

/// The changes list: the repository and branch, the changed files by group (staged,
/// unstaged, untracked, conflicted; only those with files) and the recent commits. A file opens
/// its diff, paged through its group (`DiffView`); an untracked or conflicted file opens in Quick
/// Look through the file browser's download, an untracked folder as a folder. Read-only.
///
/// Lives on the file browser's stack: the first screen (⋯ → View Changes) or pushed from a folder
/// (its Changes button). Pull to refresh runs git again.
struct ChangesView: View {
    @Environment(FileBrowserModel.self) private var files
    @State private var model: ChangesModel
    /// Bumped by Refresh and Try Again: the load runs in the screen's task (`task(id:)`), so it
    /// ends when the screen goes away.
    @State private var reloads = 0
    /// The `reloads` value last loaded for: coming back from a pushed screen loads nothing.
    @State private var loadedFor = 0
    #if DEBUG
        @State private var debugDone = false
    #endif

    init(files: FileBrowserModel, path: String?) {
        _model = State(
            initialValue: ChangesModel(host: files.host, sessionID: files.sessionID, blockID: files.blockID, path: path))
    }

    var body: some View {
        content
            .background(Tokens.Palette.page)
            .navigationTitle("Changes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    if model.isLoading, model.hasLoaded {
                        ProgressView()
                    } else {
                        Button {
                            reloads += 1
                        } label: {
                            Label("Refresh", systemImage: "arrow.clockwise")
                        }
                        .disabled(model.isLoading)
                    }
                }
            }
            .task(id: reloads) {
                if reloads != loadedFor || !model.hasLoaded {
                    loadedFor = reloads
                    await model.load()
                }
                #if DEBUG
                    openDebugPage()
                #endif
            }
            .alert(
                model.refreshError.map { Text($0.title) } ?? Text(verbatim: ""),
                isPresented: Binding(get: { model.refreshError != nil }, set: { if !$0 { model.refreshError = nil } }),
                presenting: model.refreshError
            ) { _ in
                Button("OK", role: .cancel) {}
            } message: { error in
                Text(error.message)
            }
    }

    @ViewBuilder private var content: some View {
        switch model.state {
        case .loading:
            VStack(spacing: Tokens.Space.m) {
                ProgressView()
                Text("Running git on the Mac…")
                    .font(Tokens.Font.detail)
                    .foregroundStyle(Tokens.Palette.muted)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let error):
            ContentUnavailableView {
                Label(error.title, systemImage: error.symbol)
            } description: {
                Text(error.message)
            } actions: {
                Button("Try Again") { reloads += 1 }
                    .buttonStyle(.bordered)
                    .disabled(model.isLoading)
            }
        case .loaded(let snapshot):
            list(snapshot)
        }
    }

    private func list(_ snapshot: ChangesSnapshot) -> some View {
        let groups = ChangeGroup.allCases.compactMap { group -> (ChangeGroup, [ChangedFile])? in
            let rows = ChangedFile.rows(group, in: snapshot)
            return rows.isEmpty ? nil : (group, rows)
        }
        return List {
            Section {
                RepositoryHeader(snapshot: snapshot, folder: model.path)
            }
            if groups.isEmpty {
                Section {
                    CleanRow()
                }
            }
            ForEach(Array(groups.enumerated()), id: \.element.0) { index, item in
                let (group, rows) = item
                Section {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { position, file in
                        row(file, at: position, of: rows, in: group)
                    }
                } header: {
                    SectionCountHeader(title: group.title, count: rows.count)
                } footer: {
                    if snapshot.truncated, index == groups.count - 1 {
                        Text("Diff too large; showing the first 5 MB.")
                            .font(Tokens.Font.detail)
                            .foregroundStyle(Tokens.Palette.muted)
                    }
                }
            }
            if !snapshot.commits.isEmpty {
                Section {
                    ForEach(snapshot.commits) { commit in
                        NavigationLink(value: FileRoute.commit(CommitPage(model: model, commit: commit))) {
                            CommitRow(commit: commit)
                        }
                    }
                } header: {
                    Text("Recent Commits")
                }
            }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(.compact)
        .contentMargins(.top, Tokens.Space.m, for: .scrollContent)
        .scrollContentBackground(.hidden)
        .environment(\.defaultMinListRowHeight, Tokens.Size.touch)
        .refreshable { await model.load() }
    }

    @ViewBuilder private func row(
        _ file: ChangedFile, at position: Int, of rows: [ChangedFile], in group: ChangeGroup
    ) -> some View {
        if group.hasDiffs {
            NavigationLink(value: FileRoute.diffs(pages(group, rows, at: position))) {
                ChangeRow(file: file, showsStat: true)
            }
        } else if file.isFolder, let full = model.fullPath(file.path) {
            NavigationLink(value: FileRoute.directory(String(full.dropLast()))) {
                ChangeRow(file: file, showsStat: false)
            }
        } else if let full = model.fullPath(file.path) {
            Button {
                files.open(full, name: file.name)
            } label: {
                ChangeRow(
                    file: file, showsStat: false, opensPreview: true,
                    busy: files.download.map { $0.path == full && $0.isActive } ?? false)
            }
            .buttonStyle(.plain)
            .accessibilityHint(Text("Opens a preview"))
        } else {
            ChangeRow(file: file, showsStat: false)
        }
    }

    /// The diff pages of a group, opened at `position`: the same value for the same rows, so the
    /// list's links stay put between updates.
    private func pages(_ group: ChangeGroup, _ rows: [ChangedFile], at position: Int) -> DiffPages {
        DiffPages(key: "\(ObjectIdentifier(model))/\(group)#\(model.generation)", files: rows, start: position)
    }

    #if DEBUG
        /// `TRIKE_DEBUG_SCREEN=diff` (or `TRIKE_DEBUG_CHANGES=commit`): a diff or a commit on top,
        /// once loaded.
        private func openDebugPage() {
            guard !debugDone, let snapshot = model.snapshot else { return }
            debugDone = true
            let options = DebugLaunch.current.changes
            if options["commit"] != nil, let commit = snapshot.commits.first {
                files.stack.append(.commit(CommitPage(model: model, commit: commit)))
            } else if DebugLaunch.current.screen == .diff {
                let group: ChangeGroup = options["staged"] != nil ? .staged : .unstaged
                let rows = ChangedFile.rows(group, in: snapshot)
                guard !rows.isEmpty else { return }
                let position = min(max(Int(options["file"] ?? "") ?? 0, 0), rows.count - 1)
                files.stack.append(.diffs(pages(group, rows, at: position)))
            }
        }
    #endif
}

// MARK: - Rows

/// The repository's name (the work tree's top folder), the branch, and how far it is ahead of
/// and behind its upstream.
private struct RepositoryHeader: View {
    let snapshot: ChangesSnapshot
    /// Where git ran (shown when it is below the top).
    let folder: String?

    var body: some View {
        let status = snapshot.status
        VStack(alignment: .leading, spacing: Tokens.Space.xs) {
            HStack(spacing: Tokens.Space.s) {
                Image(systemName: "folder.fill")
                    .foregroundStyle(Tokens.Palette.accent)
                    .accessibilityHidden(true)
                Text(verbatim: name)
                    .font(Tokens.Font.title)
                    .foregroundStyle(Tokens.Palette.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            HStack(spacing: Tokens.Space.m) {
                HStack(spacing: Tokens.Space.xs) {
                    Image(systemName: "arrow.triangle.branch")
                        .accessibilityHidden(true)
                    if let branch = status.branch {
                        Text(verbatim: branch)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } else {
                        Text("Detached HEAD")
                    }
                }
                .font(Tokens.Font.mono)
                .foregroundStyle(Tokens.Palette.ink)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(
                    status.branch.map { Text("Branch \($0)") } ?? Text("Detached HEAD"))
                if status.ahead > 0 {
                    count(status.ahead, symbol: "arrow.up")
                        .accessibilityLabel(Text("\(status.ahead) ahead"))
                }
                if status.behind > 0 {
                    count(status.behind, symbol: "arrow.down")
                        .accessibilityLabel(Text("\(status.behind) behind"))
                }
            }
            if let below {
                Text(verbatim: below)
                    .font(Tokens.Font.detail)
                    .foregroundStyle(Tokens.Palette.muted)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
        }
        .padding(.vertical, Tokens.Space.xs)
    }

    private var name: String {
        guard let root = snapshot.root ?? folder else { return String(localized: "Repository") }
        let last = (root as NSString).lastPathComponent
        return last.isEmpty ? root : last
    }

    /// The folder git ran in, relative to the top, when it is below it ("Sources/App").
    private var below: String? {
        guard let root = snapshot.root, let folder, folder.hasPrefix(root + "/") else { return nil }
        return String(folder.dropFirst(root.count + 1))
    }

    private func count(_ value: Int, symbol: String) -> some View {
        HStack(spacing: Tokens.Space.xxs) {
            Image(systemName: symbol)
            Text(verbatim: "\(value)")
        }
        .font(Tokens.Font.mono)
        .foregroundStyle(Tokens.Palette.muted)
        .accessibilityElement(children: .ignore)
    }
}

/// Nothing changed.
private struct CleanRow: View {
    var body: some View {
        HStack(spacing: Tokens.Space.m) {
            Image(systemName: "checkmark.circle.fill")
                .font(Tokens.Font.body)
                .foregroundStyle(Tokens.Palette.ok)
                .frame(width: Tokens.Size.smallTile)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Tokens.Space.xxs) {
                Text("No changes")
                    .font(Tokens.Font.body)
                    .foregroundStyle(Tokens.Palette.ink)
                Text("The working tree is clean.")
                    .font(Tokens.Font.detail)
                    .foregroundStyle(Tokens.Palette.muted)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// A section title with its count at the trailing end.
struct SectionCountHeader: View {
    let title: LocalizedStringKey
    let count: Int

    var body: some View {
        HStack {
            Text(title)
            Spacer(minLength: Tokens.Space.s)
            Text(verbatim: "\(count)")
                .monospacedDigit()
        }
    }
}

/// A changed file: its git letter, name and folder (muted), and its added / removed line counts.
struct ChangeRow: View {
    let file: ChangedFile
    let showsStat: Bool
    /// A tap opens the file in Quick Look (untracked, conflicted): a muted eye at the end.
    var opensPreview = false
    var busy = false

    var body: some View {
        HStack(spacing: Tokens.Space.m) {
            Image(systemName: ChangeCode.symbol(file.code))
                .font(Tokens.Font.body)
                .foregroundStyle(ChangeCode.color(file.code))
                .frame(width: Tokens.Size.smallTile)
                .accessibilityLabel(Text(ChangeCode.name(file.code)))
            VStack(alignment: .leading, spacing: Tokens.Space.xxs) {
                Text(verbatim: file.name + (file.isFolder ? "/" : ""))
                    .font(Tokens.Font.body)
                    .foregroundStyle(Tokens.Palette.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let detail {
                    Text(verbatim: detail)
                        .font(Tokens.Font.detail)
                        .foregroundStyle(Tokens.Palette.muted)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
            }
            .layoutPriority(1)
            Spacer(minLength: 0)
            if busy {
                ProgressView()
            } else if showsStat, let diff = file.diff {
                DiffStat(diff: diff)
            } else if opensPreview {
                Image(systemName: "eye")
                    .font(Tokens.Font.detail)
                    .foregroundStyle(Tokens.Palette.muted)
                    .accessibilityHidden(true)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    /// The folder, or where a rename came from.
    private var detail: String? {
        if let original = file.originalPath {
            return String(localized: "from \(original)")
        }
        return file.folder.isEmpty ? nil : file.folder
    }
}

/// "+12 −3" (added in `ok`, removed in `danger`; a count of 0 is left out unless both are);
/// "Binary" for a binary file.
struct DiffStat: View {
    let diff: FileDiff

    var body: some View {
        Group {
            if diff.isBinary {
                Text("Binary")
                    .foregroundStyle(Tokens.Palette.muted)
            } else {
                HStack(spacing: Tokens.Space.xs) {
                    if diff.added > 0 || diff.removed == 0 {
                        Text(verbatim: "+\(diff.added)")
                            .foregroundStyle(Tokens.Palette.ok)
                    }
                    if diff.removed > 0 {
                        Text(verbatim: "−\(diff.removed)")
                            .foregroundStyle(Tokens.Palette.danger)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text("\(diff.added) added, \(diff.removed) removed"))
            }
        }
        .font(Tokens.Font.mono)
        .lineLimit(1)
        .fixedSize()
    }
}

/// A commit: its subject, short hash, author and how long ago.
private struct CommitRow: View {
    let commit: GitCommit

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Space.xxs) {
            Text(verbatim: commit.subject.isEmpty ? String(commit.id.prefix(7)) : commit.subject)
                .font(Tokens.Font.body)
                .foregroundStyle(Tokens.Palette.ink)
                .lineLimit(2)
            HStack(spacing: Tokens.Space.s) {
                Text(verbatim: String(commit.id.prefix(7)))
                    .font(Tokens.Font.mono)
                    .foregroundStyle(Tokens.Palette.accent)
                Text(verbatim: "\(commit.author) · \(commit.date.formatted(.relative(presentation: .named)))")
                    .font(Tokens.Font.detail)
                    .foregroundStyle(Tokens.Palette.muted)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, Tokens.Space.xxs)
        .accessibilityElement(children: .combine)
    }
}
