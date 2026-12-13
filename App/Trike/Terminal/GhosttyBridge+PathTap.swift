import GhosttyTerminal
import TrikeClient
import TrikeSession
import UIKit

/// Tap a path to open it: the cell under a plain tap, its row's text, and the
/// path-like token there (`PathTap`).
extension GhosttyBridge {
    /// A plain tap at `point` (view points): the path-like token in the cell under it, if any, goes
    /// to `onPathTap`. Not while a program captures the mouse (the tap is the program's), nor
    /// before the grid is known. The cell: the tap less Ghostty's padding, over the cell size; its
    /// row read back (`readViewportText`, one line per viewport row, as `contentBottom` reads it),
    /// the cell column turned into a character index (a wide character takes two cells).
    func plainTap(at point: CGPoint) {
        guard let onPathTap, let candidate = pathCandidate(at: point) else { return }
        onPathTap(candidate)
    }

    private func pathCandidate(at point: CGPoint) -> PathCandidate? {
        guard !view.isMouseCaptured, let grid, cellSize.width > 0, cellSize.height > 0 else { return nil }
        let x = point.x - Self.surfacePadding.width / 2
        let y = point.y - Self.surfacePadding.height / 2
        guard x >= 0, y >= 0 else { return nil }
        let column = Int(x / cellSize.width)
        let row = Int(y / cellSize.height)
        guard column < grid.columns, row < grid.rows, let text = viewportText() else { return nil }
        let rows = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard rows.indices.contains(row) else { return nil }
        let line = String(rows[row])
        guard let index = PathTap.characterIndex(in: line, cell: column) else { return nil }
        return PathTap.candidate(in: line, at: index)
    }

    #if DEBUG
        /// `TRIKE_DEBUG_PATH_TAP=<row>,<col>`: a plain tap at the middle of that cell, as a finger's
        /// would arrive (the same mapping back to the cell). Says in the log whether a path was
        /// found (never the path).
        func debugTap(row: Int, column: Int) {
            let point = CGPoint(
                x: Self.surfacePadding.width / 2 + (CGFloat(column) + 0.5) * cellSize.width,
                y: Self.surfacePadding.height / 2 + (CGFloat(row) + 0.5) * cellSize.height)
            guard let candidate = pathCandidate(at: point) else {
                TrikeLog.log("terminal", "debug path tap: no path")
                return
            }
            let line = candidate.line.map(String.init) ?? "none"
            TrikeLog.log("terminal", "debug path tap: a path of \(candidate.path.count) characters, line \(line)")
            onPathTap?(candidate)
        }
    #endif
}
