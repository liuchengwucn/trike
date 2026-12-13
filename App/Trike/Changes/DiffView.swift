import SwiftUI
import TrikeSession
import UIKit

/// One file's diff, paged sideways through the files of its group or commit: the
/// path, then each hunk under its header, lines in the terminal's font and size with old and new
/// line numbers in a muted gutter, added and removed lines on tinted backgrounds and the words
/// that changed within a line darker. Long lines wrap. No syntax highlighting.
struct DiffView: View {
    let pages: DiffPages

    @Environment(AppModel.self) private var app
    /// The page shown (a paging scroll view's position; nil before it has laid out).
    @State private var position: Int?
    @State private var layouts = DiffLayouts()

    init(pages: DiffPages) {
        self.pages = pages
        _position = State(initialValue: min(max(pages.start, 0), max(pages.files.count - 1, 0)))
    }

    private var selection: Int { position ?? pages.start }

    var body: some View {
        let style = DiffStyle(appearance: app.appearance)
        let files = pages.files
        // A paging scroll view rather than a page-style TabView, which stops its pages short of
        // the home indicator. The pages take the whole height and keep their content clear of
        // the bars with margins, so a diff scrolls under the navigation bar and the home
        // indicator.
        GeometryReader { proxy in
            let insets = proxy.safeAreaInsets
            ScrollView(.horizontal) {
                LazyHStack(spacing: 0) {
                    ForEach(files.indices, id: \.self) { index in
                        DiffFileView(
                            file: files[index], layout: layouts.layout(of: files[index], at: index), style: style,
                            insets: insets
                        )
                        .containerRelativeFrame([.horizontal, .vertical])
                        .id(index)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.paging)
            .scrollPosition(id: $position)
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .ignoresSafeArea(.container, edges: [.top, .bottom])
        }
        .background(Tokens.Palette.surface)
        .navigationTitle(Text(verbatim: current?.name ?? ""))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 0) {
                    Text(verbatim: current?.name ?? "")
                        .font(Tokens.Font.body.weight(.semibold))
                        .foregroundStyle(Tokens.Palette.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if files.count > 1 {
                        Text("\(selection + 1) of \(files.count)")
                            .font(Tokens.Font.detail)
                            .foregroundStyle(Tokens.Palette.muted)
                            .monospacedDigit()
                    }
                }
                .accessibilityElement(children: .combine)
            }
            if files.count > 1 {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        withAnimation(.snappy) { position = selection - 1 }
                    } label: {
                        Label("Previous File", systemImage: "chevron.left")
                    }
                    .disabled(selection <= 0)
                    .keyboardShortcut("[", modifiers: .command)
                    Button {
                        withAnimation(.snappy) { position = selection + 1 }
                    } label: {
                        Label("Next File", systemImage: "chevron.right")
                    }
                    .disabled(selection >= files.count - 1)
                    .keyboardShortcut("]", modifiers: .command)
                }
            }
        }
    }

    private var current: ChangedFile? {
        pages.files.indices.contains(selection) ? pages.files[selection] : nil
    }
}

/// The font and measures the diff lines are drawn with: the terminal's (Settings → Appearance).
struct DiffStyle {
    let font: Font
    /// The width of one character (the faces are monospaced).
    let characterWidth: CGFloat

    init(appearance: AppearanceSettings) {
        let size = CGFloat(appearance.fontSize)
        font = appearance.font.font(size: size)
        let measured: UIFont =
            switch appearance.font {
            case .jetBrainsMono: UIFont(name: "JetBrainsMono-Regular", size: size) ?? .monospacedSystemFont(ofSize: size, weight: .regular)
            case .systemMonospaced: .monospacedSystemFont(ofSize: size, weight: .regular)
            }
        characterWidth = ceil(("0" as NSString).size(withAttributes: [.font: measured]).width)
    }
}

/// The rows of each page, laid out once when the page first shows (a group can hold a 5 MB diff).
@MainActor
final class DiffLayouts {
    private var byIndex: [Int: DiffLayout] = [:]

    func layout(of file: ChangedFile, at index: Int) -> DiffLayout {
        if let known = byIndex[index] { return known }
        let layout = DiffLayout(file.diff)
        byIndex[index] = layout
        return layout
    }
}

/// A diff flattened into rows (a hunk header, or a line of a hunk), and the digits its line
/// numbers need.
struct DiffLayout {
    enum Row: Hashable {
        case hunk(Int)
        case line(Int, Int)
    }

    let rows: [Row]
    let digits: Int

    init(_ diff: FileDiff?) {
        var rows: [Row] = []
        var highest = 1
        for (hunkIndex, hunk) in (diff?.hunks ?? []).enumerated() {
            rows.append(.hunk(hunkIndex))
            for (lineIndex, line) in hunk.lines.enumerated() {
                rows.append(.line(hunkIndex, lineIndex))
                highest = max(highest, line.oldNumber ?? 0, line.newNumber ?? 0)
            }
        }
        self.rows = rows
        digits = String(highest).count
    }
}

// MARK: - A page

private struct DiffFileView: View {
    let file: ChangedFile
    let layout: DiffLayout
    let style: DiffStyle
    /// The bars' insets over the page (it spans the whole height).
    let insets: EdgeInsets

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                DiffFileHeader(file: file)
                    .padding(.horizontal, Tokens.Space.l)
                    .padding(.top, Tokens.Space.l)
                    .padding(.bottom, Tokens.Space.m)
                if let diff = file.diff {
                    if diff.isBinary {
                        notice("Binary file", systemImage: "doc.zipper")
                    } else if diff.hunks.isEmpty {
                        notice(
                            file.originalPath != nil ? "Renamed without changes" : "No changes to show",
                            systemImage: "doc")
                    } else {
                        ForEach(layout.rows, id: \.self) { row in
                            switch row {
                            case .hunk(let index):
                                HunkHeaderRow(hunk: diff.hunks[index], first: index == 0, style: style)
                            case .line(let hunk, let line):
                                DiffLineRow(line: diff.hunks[hunk].lines[line], digits: layout.digits, style: style)
                            }
                        }
                    }
                } else {
                    notice("This file's diff isn't available. It may be past the 5 MB limit.", systemImage: "doc")
                }
            }
            .padding(.bottom, Tokens.Space.xl)
        }
        .contentMargins(.top, insets.top, for: .scrollContent)
        .contentMargins(.bottom, insets.bottom, for: .scrollContent)
        .contentMargins(.top, insets.top, for: .scrollIndicators)
        .contentMargins(.bottom, insets.bottom, for: .scrollIndicators)
        .background(Tokens.Palette.surface)
    }

    private func notice(_ text: LocalizedStringKey, systemImage: String) -> some View {
        HStack(spacing: Tokens.Space.s) {
            Image(systemName: systemImage)
                .accessibilityHidden(true)
            Text(text)
        }
        .font(Tokens.Font.body)
        .foregroundStyle(Tokens.Palette.muted)
        .frame(maxWidth: .infinity)
        .padding(.vertical, Tokens.Space.xl)
        .padding(.horizontal, Tokens.Space.l)
        .background(Tokens.Palette.page)
        .clipShape(RoundedRectangle(cornerRadius: Tokens.Radius.card, style: .continuous))
        .padding(.horizontal, Tokens.Space.l)
    }
}

/// The page's top: the git letter, the folder (muted) over the name, where a rename came from,
/// and the line counts.
private struct DiffFileHeader: View {
    let file: ChangedFile

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Tokens.Space.s) {
            Image(systemName: ChangeCode.symbol(file.code))
                .font(Tokens.Font.body)
                .foregroundStyle(ChangeCode.color(file.code))
                .accessibilityLabel(Text(ChangeCode.name(file.code)))
            VStack(alignment: .leading, spacing: Tokens.Space.xxs) {
                if !file.folder.isEmpty {
                    Text(verbatim: file.folder + "/")
                        .font(Tokens.Font.mono)
                        .foregroundStyle(Tokens.Palette.muted)
                }
                Text(verbatim: file.name)
                    .font(Tokens.Font.body.weight(.semibold))
                    .foregroundStyle(Tokens.Palette.ink)
                if let original = file.originalPath {
                    Text("Renamed from \(original)")
                        .font(Tokens.Font.detail)
                        .foregroundStyle(Tokens.Palette.muted)
                }
            }
            .textSelection(.enabled)
            Spacer(minLength: Tokens.Space.s)
            if let diff = file.diff {
                DiffStat(diff: diff)
            }
        }
    }
}

/// "@@ -12,7 +12,8 @@ func name()" on its band, with a gap above it after the first.
private struct HunkHeaderRow: View {
    let hunk: DiffHunk
    let first: Bool
    let style: DiffStyle

    var body: some View {
        Text(verbatim: hunk.header)
            .font(style.font)
            .foregroundStyle(Tokens.Palette.muted)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Tokens.Space.s)
            .padding(.vertical, Tokens.Space.xs)
            .background(Tokens.Palette.diffHunk)
            .padding(.top, first ? 0 : Tokens.Space.m)
            .accessibilityLabel(accessibilityLabel)
    }

    /// "Lines 12 to 19": the new file's lines the hunk covers (the old file's for a deletion).
    private var accessibilityLabel: Text {
        let new = hunk.lines.compactMap(\.newNumber)
        let numbers = new.isEmpty ? hunk.lines.compactMap(\.oldNumber) : new
        guard let first = numbers.first, let last = numbers.last else { return Text(verbatim: hunk.header) }
        return first == last ? Text("Line \(first)") : Text("Lines \(first) to \(last)")
    }
}

/// One line: its old and new numbers, the + or − mark, and the text (wrapped), with the changed
/// words marked.
private struct DiffLineRow: View {
    let line: DiffLine
    let digits: Int
    let style: DiffStyle

    var body: some View {
        let gutter = CGFloat(digits) * style.characterWidth + Tokens.Space.s
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            number(line.oldNumber)
                .frame(width: gutter, alignment: .trailing)
            number(line.newNumber)
                .frame(width: gutter, alignment: .trailing)
            marker
                .frame(width: style.characterWidth * 2)
            content
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(style.font)
        .padding(.trailing, Tokens.Space.s)
        .background(background)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(Text(verbatim: String(line.text.prefix(Self.displayLimit))))
    }

    private func number(_ value: Int?) -> some View {
        Text(verbatim: value.map(String.init) ?? "")
            .foregroundStyle(Tokens.Palette.muted)
            .lineLimit(1)
    }

    @ViewBuilder private var content: some View {
        if line.kind == .noNewline {
            Text("No newline at end of file")
                .italic()
                .foregroundStyle(Tokens.Palette.muted)
        } else {
            Text(Self.attributed(line, strong: strong))
                .foregroundStyle(Tokens.Palette.ink)
        }
    }

    @ViewBuilder private var marker: some View {
        switch line.kind {
        case .added: Text(verbatim: "+").foregroundStyle(Tokens.Palette.ok)
        case .removed: Text(verbatim: "−").foregroundStyle(Tokens.Palette.danger)
        case .context, .noNewline: Text(verbatim: " ")
        }
    }

    /// The most characters of a line drawn (a minified file can have a line of megabytes); the
    /// rest is summed up in a muted tail.
    static let displayLimit = 5_000

    private var background: Color {
        switch line.kind {
        case .added: Tokens.Palette.diffAdded
        case .removed: Tokens.Palette.diffRemoved
        case .context, .noNewline: .clear
        }
    }

    private var strong: Color? {
        switch line.kind {
        case .added: Tokens.Palette.diffAddedStrong
        case .removed: Tokens.Palette.diffRemovedStrong
        case .context, .noNewline: nil
        }
    }

    private var accessibilityLabel: Text {
        switch line.kind {
        case .added: Text("Added line \(line.newNumber ?? 0)")
        case .removed: Text("Removed line \(line.oldNumber ?? 0)")
        case .context: Text("Line \(line.newNumber ?? 0)")
        case .noNewline: Text("No newline at end of file")
        }
    }

    /// The text with tabs expanded (to `Tokens.Size.tabStop` columns) and the changed ranges
    /// (Character offsets in the original text) on `strong`, cut at `displayLimit` characters
    /// with a muted "… n more characters". An empty line keeps its height.
    static func attributed(_ line: DiffLine, strong: Color?) -> AttributedString {
        guard !line.text.isEmpty else { return AttributedString(" ") }
        let total = line.text.count
        let text = total > displayLimit ? String(line.text.prefix(displayLimit)) : line.text
        var result = AttributedString()
        var column = 0
        var index = text.startIndex
        var offset = 0
        let ranges = strong == nil ? [] : line.changedRanges.sorted { $0.lowerBound < $1.lowerBound }
        func take(upTo target: Int, marked: Bool) {
            guard target > offset else { return }
            let end = text.index(index, offsetBy: target - offset, limitedBy: text.endIndex) ?? text.endIndex
            var piece = AttributedString(expand(text[index..<end], column: &column))
            if marked, let strong { piece.backgroundColor = strong }
            result += piece
            index = end
            offset = target
        }
        for range in ranges where range.upperBound > offset {
            take(upTo: range.lowerBound, marked: false)
            take(upTo: range.upperBound, marked: true)
        }
        take(upTo: Int.max, marked: false)
        if total > displayLimit {
            var tail = AttributedString(" " + String(localized: "… \(total - displayLimit) more characters"))
            tail.foregroundColor = Tokens.Palette.muted
            result += tail
        }
        return result
    }

    /// `text` with each tab turned into spaces to the next tab stop; `column` carries on.
    private static func expand(_ text: Substring, column: inout Int) -> String {
        guard text.contains("\t") else {
            column += text.count
            return String(text)
        }
        var out = ""
        for character in text {
            if character == "\t" {
                let spaces = Tokens.Size.tabStop - column % Tokens.Size.tabStop
                out += String(repeating: " ", count: spaces)
                column += spaces
            } else {
                out.append(character)
                column += 1
            }
        }
        return out
    }
}
