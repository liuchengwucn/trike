import Foundation
import TrikeProtocol

/// The programs the app draws its own icon for; anything else is `other`.
public enum ProgramKind: String, Sendable, Hashable, CaseIterable {
    case claude, codex, gemini, antigravity, opencode, cursor, copilot, vim, emacs, node, python, git, ssh, docker, top,
        shell, other
}

/// What runs in a pane, for its icon and short name.
public struct ProgramIdentity: Sendable, Hashable {
    public let kind: ProgramKind
    public let name: String  // shown, e.g. "claude", "npm", "zsh"

    public init(kind: ProgramKind, name: String) {
        self.kind = kind
        self.name = name
    }

    /// Identifies a pane's program, first match wins:
    /// 1. `statusApp`, the root status record's `effective_app ?? app` (right even inside ssh);
    /// 2. the foreground process (`terminal.process`; its whole result or just `foreground`):
    ///    the first of `script`, `argv0`, `name`, without a leading `-`, first word, last path
    ///    component (`-zsh` → `zsh`, `npm exec x` → `npm`);
    /// 3. the title's first word;
    /// 4. else a shell.
    public static func identify(statusApp: String?, process: JSONValue?, title: String?) -> ProgramIdentity {
        if let app = word(statusApp) { return ProgramIdentity(kind: kind(of: app), name: displayName(app)) }
        let foreground = process?["foreground"] ?? process
        for field in ["script", "argv0", "name"] {
            if let label = word(foreground?[field]?.stringValue) {
                return ProgramIdentity(kind: kind(of: label), name: displayName(label))
            }
        }
        if let first = title?.split(whereSeparator: \.isWhitespace).first, let label = word(String(first)) {
            return ProgramIdentity(kind: kind(of: label), name: displayName(label))
        }
        return ProgramIdentity(kind: .shell, name: "shell")
    }

    /// The program word in `text`: leading `-` dropped, first word, last path component.
    private static func word(_ text: String?) -> String? {
        guard var text = text?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        while text.hasPrefix("-") { text.removeFirst() }
        guard let first = text.split(whereSeparator: \.isWhitespace).first else { return nil }
        let component = first.split(separator: "/").last.map(String.init) ?? ""
        return component.isEmpty ? nil : component
    }

    /// The short name shown: agents by their usual name (`claude-code` → `claude`), others as found.
    private static func displayName(_ word: String) -> String {
        switch word.lowercased() {
        case "claude-code": "claude"
        case "cursor-agent": "cursor"
        default: word
        }
    }

    static func kind(of word: String) -> ProgramKind {
        let name = word.lowercased()
        switch name {
        case "claude", "claude-code": return .claude
        case "codex": return .codex
        case "gemini": return .gemini
        case "antigravity", "agy": return .antigravity
        case "opencode": return .opencode
        case "cursor", "cursor-agent": return .cursor
        case "copilot": return .copilot
        case "vim", "nvim", "vi": return .vim
        case "emacs": return .emacs
        case "node", "npm", "npx", "pnpm", "bun", "deno": return .node
        case "python", "python3", "uv", "ipython": return .python
        case "git", "lazygit", "tig": return .git
        case "ssh", "mosh": return .ssh
        case "docker", "podman": return .docker
        case "top", "htop", "btop": return .top
        case "zsh", "bash", "fish", "sh", "login", "nu": return .shell
        default:
            // Versioned interpreters (`python3.12`) and scripts by their extension.
            if name.hasPrefix("python3.") || name.hasSuffix(".py") { return .python }
            if [".js", ".mjs", ".cjs", ".ts"].contains(where: name.hasSuffix) { return .node }
            return .other
        }
    }
}
