import SwiftUI
import TrikeSession
import UIKit

/// One commit: its subject, author, date and full hash (copyable), then its files as
/// in the changes list, each opening the diff pages. A merge shows its changes against its first
/// parent (`GitChanges.show`).
struct CommitView: View {
    let page: CommitPage

    private enum Phase {
        case loading
        /// The files, and whether the diff hit the 5 MB cap.
        case loaded([ChangedFile], truncated: Bool)
        case failed(ChangesError)
    }

    @State private var phase: Phase = .loading
    @State private var copied = false
    /// Bumped by Try Again: the load runs in the screen's task (`task(id:)`).
    @State private var reloads = 0
    @State private var loadedFor = 0

    private var commit: GitCommit { page.commit }

    var body: some View {
        List {
            Section {
                header
            }
            files
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(.compact)
        .contentMargins(.top, Tokens.Space.m, for: .scrollContent)
        .scrollContentBackground(.hidden)
        .environment(\.defaultMinListRowHeight, Tokens.Size.touch)
        .background(Tokens.Palette.page)
        .navigationTitle("Commit")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: reloads) {
            if case .loaded = phase, reloads == loadedFor { return }
            loadedFor = reloads
            await load()
        }
        .refreshable { await load() }
        .sensoryFeedback(.success, trigger: copied) { _, new in new }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: Tokens.Space.s) {
            Text(verbatim: commit.subject)
                .font(Tokens.Font.title)
                .foregroundStyle(Tokens.Palette.ink)
                .textSelection(.enabled)
            Text(
                verbatim:
                    "\(commit.author) · \(commit.date.formatted(.dateTime.year().month().day().hour().minute()))"
            )
            .font(Tokens.Font.detail)
            .foregroundStyle(Tokens.Palette.muted)
            HStack(alignment: .center, spacing: Tokens.Space.s) {
                Text(verbatim: commit.id)
                    .font(Tokens.Font.mono)
                    .foregroundStyle(Tokens.Palette.ink)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, Tokens.Space.s)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    UIPasteboard.general.string = commit.id
                    copied = true
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .labelStyle(.iconOnly)
                        .frame(minWidth: Tokens.Size.touch, minHeight: Tokens.Size.touch)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(Text(copied ? "Copied" : "Copy Commit Hash"))
            }
            .padding(.leading, Tokens.Space.m)
            .background(Tokens.Palette.page)
            .clipShape(RoundedRectangle(cornerRadius: Tokens.Radius.key, style: .continuous))
        }
        .padding(.vertical, Tokens.Space.xs)
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(2))
            copied = false
        }
    }

    @ViewBuilder private var files: some View {
        switch phase {
        case .loading:
            Section {
                HStack(spacing: Tokens.Space.m) {
                    ProgressView()
                    Text("Running git on the Mac…")
                        .font(Tokens.Font.body)
                        .foregroundStyle(Tokens.Palette.muted)
                }
            } header: {
                Text("Files")
            }
        case .failed(let error):
            Section {
                VStack(alignment: .leading, spacing: Tokens.Space.s) {
                    Label(error.title, systemImage: error.symbol)
                        .font(Tokens.Font.body.weight(.semibold))
                        .foregroundStyle(Tokens.Palette.ink)
                    Text(error.message)
                        .font(Tokens.Font.detail)
                        .foregroundStyle(Tokens.Palette.muted)
                    Button("Try Again") { reloads += 1 }
                        .buttonStyle(.bordered)
                }
                .padding(.vertical, Tokens.Space.xs)
            } header: {
                Text("Files")
            }
        case .loaded(let rows, let truncated):
            Section {
                if rows.isEmpty {
                    Text("No file changes")
                        .font(Tokens.Font.body)
                        .foregroundStyle(Tokens.Palette.muted)
                }
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, file in
                    NavigationLink(
                        value: FileRoute.diffs(
                            DiffPages(
                                key: "\(ObjectIdentifier(page.model))/commit:\(commit.id)", files: rows, start: index))
                    ) {
                        ChangeRow(file: file, showsStat: true)
                    }
                }
            } header: {
                SectionCountHeader(title: "Files", count: rows.count)
            } footer: {
                if truncated {
                    Text("Diff too large; showing the first 5 MB.")
                        .font(Tokens.Font.detail)
                        .foregroundStyle(Tokens.Palette.muted)
                }
            }
        }
    }

    private func load() async {
        do {
            let changes = try await page.model.show(commit: commit.id)
            phase = .loaded(ChangedFile.rows(commit: changes.files), truncated: changes.truncated)
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled else { return }
            phase = .failed(ChangesModel.changesError(error))
        }
    }
}
