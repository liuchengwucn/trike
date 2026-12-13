import Foundation

/// What a clipboard question is about.
public enum ClipboardRequestKind: Sendable, Equatable {
    /// A program's OSC 52 read (`ClipboardReadScanner`).
    case read
    /// The user's own paste, held back by paste protection as it may run commands.
    case paste
}

/// How a clipboard question was settled.
public enum ClipboardAnswer: Sendable, Equatable {
    /// Read: send the clipboard's text. Paste: paste.
    case allow
    /// Read: send an empty answer (so the program does not wait for one). Paste: drop it.
    case refuse
    /// Read only: send nothing. The user answered (allowed or refused) more than
    /// `ClipboardAsking.answerTimeout` after the read arrived; the program has most likely given
    /// up waiting, and a late answer would arrive as typed text.
    case drop
}

/// The page's clipboard questions: one shown at a time, in order of arrival, with the rules that
/// keep a program from flooding the user with them. Pure state; the caller passes the time.
///
/// - A read from a pane that already has a read waiting or shown joins it: every waiter gets the
///   one decision.
/// - After the user refuses a pane's read, that pane's reads are refused without asking until the
///   user sends input to the pane (`noteInput`) or `lockout` has passed. A program asking in a loop
///   would otherwise bring the alert back at once, and the alert keeps the user from typing
///   Ctrl-C.
/// - A question is shown only once it is `ready` (a read waits for its program's name), never
///   sooner than `gap` after the previous one went away (an alert presented while the last one is
///   still being dismissed can be lost), and never while the page is covered. Every promotion goes
///   through `promote(now:covered:)`.
public struct ClipboardAsking<Waiter> {
    public struct Question {
        public let id: Int
        /// The pane (block ID) that asked.
        public let pane: String
        public let kind: ClipboardRequestKind
        public let askedAt: ContinuousClock.Instant
        /// Everyone waiting for this decision, first asker first.
        public fileprivate(set) var waiters: [Waiter]
        public fileprivate(set) var ready: Bool
    }

    public enum Arrival: Equatable {
        /// A new question (shown once ready and promoted).
        case asked(id: Int)
        /// Added to the pane's read already waiting or shown.
        case joined(id: Int)
        /// Refused without asking (the pane's reads are locked out): answer it `.refuse` now.
        case refused
    }

    public enum Promotion: Equatable {
        /// This question is shown now.
        case shown(id: Int)
        /// Call `promote(now:)` again after this long.
        case wait(Duration)
        /// Nothing to show now (one is shown, none is waiting, or the next is not ready).
        case idle
        /// One is due, but something covers the page (an alert presented under a sheet can be
        /// lost while the question stays `current`). Call `promote(now:covered:)` again once the
        /// page is uncovered.
        case covered
    }

    /// The least time between one question going and the next being shown.
    public static var gap: Duration { .milliseconds(400) }
    /// How long a refused pane's reads stay refused without asking (unless the user types first).
    public static var lockout: Duration { .seconds(30) }
    /// A read answered later than this is dropped (`ClipboardAnswer.drop`), whatever the answer.
    /// Measured from the read's arrival here (`Question.askedAt`), not from when the program sent
    /// it: output replayed after a RESUME can be older.
    public static var answerTimeout: Duration { .seconds(30) }

    /// The question shown.
    public private(set) var current: Question?
    /// The questions after it, in order.
    public private(set) var waiting: [Question] = []
    private var lastDismissal: ContinuousClock.Instant?
    /// Panes whose last read was refused, and when.
    private var refusedReads: [String: ContinuousClock.Instant] = [:]
    private var nextID = 1

    public init() {}

    public mutating func ask(
        pane: String, kind: ClipboardRequestKind, waiter: Waiter, ready: Bool, now: ContinuousClock.Instant
    ) -> Arrival {
        if kind == .read {
            if let refused = refusedReads[pane] {
                if now - refused < Self.lockout { return .refused }
                refusedReads[pane] = nil
            }
            if var shown = current, shown.pane == pane, shown.kind == .read {
                shown.waiters.append(waiter)
                current = shown
                return .joined(id: shown.id)
            }
            if let index = waiting.firstIndex(where: { $0.pane == pane && $0.kind == .read }) {
                waiting[index].waiters.append(waiter)
                return .joined(id: waiting[index].id)
            }
        }
        let question = Question(id: nextID, pane: pane, kind: kind, askedAt: now, waiters: [waiter], ready: ready)
        nextID += 1
        waiting.append(question)
        return .asked(id: question.id)
    }

    /// The question can be shown (its read now has its program's name). Then `promote(now:)`.
    /// False if it is no longer waiting (its pane went away meanwhile).
    @discardableResult
    public mutating func markReady(_ id: Int) -> Bool {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return false }
        waiting[index].ready = true
        return true
    }

    /// Shows the next question if one is due. `covered`: something is presented over the page, so
    /// nothing is shown (`.covered`); a read left waiting still drops after `answerTimeout`.
    public mutating func promote(now: ContinuousClock.Instant, covered: Bool = false) -> Promotion {
        guard current == nil, let next = waiting.first, next.ready else { return .idle }
        if covered { return .covered }
        if let last = lastDismissal, now - last < Self.gap { return .wait(Self.gap - (now - last)) }
        current = waiting.removeFirst()
        return .shown(id: next.id)
    }

    /// The user answered the shown question `id`: its waiters and how to answer them; nil if
    /// `id` is not the one shown. Then `promote(now:)`.
    public mutating func answer(
        _ id: Int, allow: Bool, now: ContinuousClock.Instant
    ) -> (waiters: [Waiter], kind: ClipboardRequestKind, answer: ClipboardAnswer)? {
        guard let question = current, question.id == id else { return nil }
        current = nil
        lastDismissal = now
        if question.kind == .read && !allow { refusedReads[question.pane] = now }
        let answer: ClipboardAnswer
        if question.kind == .read && now - question.askedAt > Self.answerTimeout {
            answer = .drop
        } else {
            answer = allow ? .allow : .refuse
        }
        return (question.waiters, question.kind, answer)
    }

    /// The user sent input to `pane`: its reads are asked about again.
    public mutating func noteInput(pane: String) {
        if refusedReads[pane] != nil { refusedReads[pane] = nil }
    }

    /// Takes out every question of a pane not in `panes` (closed, or the page is going: pass an
    /// empty set). Answer their waiters `.refuse`. Then `promote(now:)`.
    public mutating func remove(keeping panes: Set<String>, now: ContinuousClock.Instant) -> [Question] {
        var removed = waiting.filter { !panes.contains($0.pane) }
        waiting.removeAll { !panes.contains($0.pane) }
        if let shown = current, !panes.contains(shown.pane) {
            removed.insert(shown, at: 0)
            current = nil
            lastDismissal = now
        }
        return removed
    }
}

/// A pane's title as the clipboard question shows it. The title is the program's to set (OSC 0/2),
/// so it is kept out of the alert's title and cleaned up: no format characters (bidi controls,
/// zero-width ones), no quotation marks (it is shown in quotes), whitespace and control characters
/// collapsed to single spaces, at most `maxLength` characters (then "…"). Nil when nothing is left.
public enum ClipboardPaneName {
    public static let maxLength = 32

    private static let quotes: Set<Character> = [
        "“", "”", "\"", "'", "‘", "’", "「", "」", "『", "』", "«", "»", "„", "‚", "‹", "›",
    ]

    public static func sanitize(_ title: String?) -> String? {
        guard let title else { return nil }
        var scalars = String.UnicodeScalarView()
        for scalar in title.unicodeScalars where scalar.properties.generalCategory != .format {
            let isSpace = scalar.properties.isWhitespace || scalar.properties.generalCategory == .control
            scalars.append(isSpace ? " " : scalar)
        }
        let words = String(scalars).filter { !quotes.contains($0) }.split(separator: " ")
        let text = words.joined(separator: " ")
        guard !text.isEmpty else { return nil }
        guard text.count > maxLength else { return text }
        return String(text.prefix(maxLength - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }
}
