import Observation
import SwiftUI
import TrikeSession

/// Where a pane sits, as frozen when its question arrived: its title, and its place when the tab is
/// split.
struct ClipboardPanePlace {
    /// The pane's terminal title (else its label), as reported (cleaned up when shown); nil when it
    /// has neither.
    var title: String?
    /// 1-based in the order the panes are seen (`WindowLayout.visualOrder`), and the tab's pane
    /// count; nil when the tab has one pane.
    var position: (index: Int, count: Int)?
}

/// The page's clipboard questions (`ClipboardQuestion`), shown one at a time in a centered alert:
/// a program's clipboard read and a paste held back as it may run commands. The rules (one alert
/// at a time, duplicates joined, a refused pane left alone for a while, late answers dropped) are
/// `ClipboardAsking`'s; this adds the texts, the clock and the timer.
@MainActor
@Observable
final class ClipboardQuestions {
    /// The question on screen, with its texts fixed when it arrived.
    struct Shown: Identifiable {
        let id: Int
        let kind: ClipboardRequestKind
        let title: String
        let message: String
    }

    private(set) var shown: Shown?
    @ObservationIgnored private var asking = ClipboardAsking<ClipboardQuestion>()
    /// Each question's title and message, set once it is ready.
    @ObservationIgnored private var texts: [Int: (title: String, message: String)] = [:]
    @ObservationIgnored private var promotion: Task<Void, Never>?

    /// A question from `pane`. A read waits for `program` (the foreground program's name, nil if
    /// unknown in time) before it can be shown; the title then never changes.
    func ask(
        _ question: ClipboardQuestion, pane: String, place: ClipboardPanePlace,
        program: @escaping @MainActor () async -> String?
    ) {
        let kind = question.kind
        switch asking.ask(pane: pane, kind: kind, waiter: question, ready: kind == .paste, now: .now) {
        case .refused:
            question.answer(.refuse)
        case .joined:
            break
        case .asked(let id):
            guard kind == .read else {
                texts[id] = Self.pasteTexts
                promote()
                return
            }
            Task { @MainActor [weak self] in
                let name = await program()
                guard let self else { return }
                guard asking.markReady(id) else { return }  // its pane went away meanwhile
                texts[id] = Self.readTexts(program: name, place: place)
                promote()
            }
        }
    }

    func answer(_ shown: Shown, allow: Bool) {
        guard let answered = asking.answer(shown.id, allow: allow, now: .now) else { return }
        settle(shown.id)
        for waiter in answered.waiters { waiter.answer(answered.answer) }
        promote()
    }

    /// The user typed into `pane`: its reads are asked about again.
    func noteInput(pane: String) {
        asking.noteInput(pane: pane)
    }

    /// Refuses the questions of panes not in `panes` (closed); an empty set refuses them all (the
    /// page is closing).
    func keepOnly(_ panes: Set<String>) {
        let removed = asking.remove(keeping: panes, now: .now)
        guard !removed.isEmpty else { return }
        for question in removed {
            settle(question.id)
            for waiter in question.waiters { waiter.answer(.refuse) }
        }
        if panes.isEmpty {
            promotion?.cancel()
        } else {
            promote()
        }
    }

    private func settle(_ id: Int) {
        texts[id] = nil
        if shown?.id == id { shown = nil }
    }

    /// The one place a question comes on screen: at once, or after `ClipboardAsking.gap` since the
    /// last one went. Not while something is presented over the page (a sheet, a popover, another
    /// alert): SwiftUI can drop an alert presented under it and leave the question shown, which
    /// would hold every later question back. Checked again every `coveredRetry` until uncovered.
    private func promote() {
        promotion?.cancel()
        promotion = nil
        switch asking.promote(now: .now, covered: AppModel.isPresenting) {
        case .shown(let id):
            guard let question = asking.current, let text = texts[id] else { return }
            shown = Shown(id: id, kind: question.kind, title: text.title, message: text.message)
        case .wait(let delay):
            retry(after: delay)
        case .covered:
            retry(after: Self.coveredRetry)
        case .idle:
            break
        }
    }

    /// How often a question held back by a presentation over the page checks again.
    private static let coveredRetry = Duration.milliseconds(500)

    private func retry(after delay: Duration) {
        promotion = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.promote()
        }
    }

    private static var pasteTexts: (title: String, message: String) {
        (
            String(localized: "Paste text that may run commands?"),
            String(localized: "It has line breaks or control characters that the program could run as commands.")
        )
    }

    /// The title names only the program, as the Mac reported it (argv0 can be anything a program
    /// chooses, so it is a hint, not proof). The pane's title is the program's to set too: it goes
    /// into the message, labelled and cleaned up (`ClipboardPaneName`), never into the title.
    private static func readTexts(program: String?, place: ClipboardPanePlace) -> (title: String, message: String) {
        let title =
            program.map { String(localized: "Allow \($0) to read the clipboard?") }
            ?? String(localized: "Allow a program to read the clipboard?")
        let pane: String? =
            switch (ClipboardPaneName.sanitize(place.title), place.position) {
            case (let name?, let position?): String(localized: "Pane: “\(name)” · \(position.index) of \(position.count)")
            case (let name?, nil): String(localized: "Pane: “\(name)”")
            case (nil, let position?): String(localized: "Pane \(position.index) of \(position.count)")
            case (nil, nil): nil
            }
        let body = String(localized: "The text you copied on this device would go to it on the Mac.")
        return (title, pane.map { "\($0)\n\(body)" } ?? body)
    }
}

extension View {
    /// Shows `questions` one at a time.
    func clipboardQuestions(_ questions: ClipboardQuestions) -> some View {
        modifier(ClipboardQuestionAlert(questions: questions))
    }
}

private struct ClipboardQuestionAlert: ViewModifier {
    let questions: ClipboardQuestions

    func body(content: Content) -> some View {
        let shown = questions.shown
        content
            .alert(shown?.title ?? "", isPresented: isPresented, presenting: shown) { shown in
                switch shown.kind {
                case .read:
                    Button("Don't Allow", role: .cancel) { questions.answer(shown, allow: false) }
                    Button("Allow") { questions.answer(shown, allow: true) }
                case .paste:
                    Button("Cancel", role: .cancel) { questions.answer(shown, allow: false) }
                    Button("Paste") { questions.answer(shown, allow: true) }
                }
            } message: { shown in
                Text(shown.message)
            }
            #if DEBUG
                // `TRIKE_DEBUG_CLIPBOARD=allow|deny`: answered that way after a moment (no taps in
                // the simulator check).
                .task(id: shown?.id) {
                    guard let shown, let allow = DebugLaunch.current.clipboardAnswer else { return }
                    try? await Task.sleep(for: .seconds(3))
                    guard !Task.isCancelled else { return }
                    questions.answer(shown, allow: allow)
                }
            #endif
    }

    /// Closed some other way than by its buttons: refused.
    private var isPresented: Binding<Bool> {
        Binding(
            get: { questions.shown != nil },
            set: { presented in
                if !presented, let shown = questions.shown { questions.answer(shown, allow: false) }
            })
    }
}
