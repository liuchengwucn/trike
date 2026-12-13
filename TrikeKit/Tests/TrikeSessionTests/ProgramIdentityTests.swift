import Testing
import TrikeProtocol

@testable import TrikeSession

private func process(name: String? = nil, argv0: String? = nil, script: String? = nil) -> JSONValue {
    var foreground: [String: JSONValue] = ["pid": 1, "path": "/usr/bin/x"]
    if let name { foreground["name"] = .string(name) }
    if let argv0 { foreground["argv0"] = .string(argv0) }
    if let script { foreground["script"] = .string(script) }
    return ["foreground": .object(foreground), "ancestors": [], "home": "/Users/me"]
}

private let mapping: [(String, ProgramKind)] = [
    ("claude", .claude), ("claude-code", .claude),
    ("codex", .codex),
    ("gemini", .gemini),
    ("antigravity", .antigravity), ("agy", .antigravity),
    ("opencode", .opencode),
    ("cursor", .cursor), ("cursor-agent", .cursor),
    ("copilot", .copilot),
    ("vim", .vim), ("nvim", .vim), ("vi", .vim),
    ("emacs", .emacs),
    ("node", .node), ("npm", .node), ("npx", .node), ("pnpm", .node), ("bun", .node), ("deno", .node),
    ("python", .python), ("python3", .python), ("uv", .python), ("ipython", .python),
    ("git", .git), ("lazygit", .git), ("tig", .git),
    ("ssh", .ssh), ("mosh", .ssh),
    ("docker", .docker), ("podman", .docker),
    ("top", .top), ("htop", .top), ("btop", .top),
    ("zsh", .shell), ("bash", .shell), ("fish", .shell), ("sh", .shell), ("login", .shell), ("nu", .shell),
    ("make", .other), ("cargo", .other),
    ("serve.py", .python), ("server.js", .node), ("build.mjs", .node), ("cli.cjs", .node), ("main.ts", .node),
]

@Test(arguments: mapping)
func processNameMapsToKind(name: String, kind: ProgramKind) {
    #expect(ProgramIdentity.identify(statusApp: nil, process: process(name: name), title: nil).kind == kind)
    // Case-insensitive.
    #expect(ProgramIdentity.identify(statusApp: nil, process: process(name: name.uppercased()), title: nil).kind == kind)
}

@Test func statusAppWinsOverProcessAndTitle() {
    // ssh in the foreground, but the program inside reports itself.
    let identity = ProgramIdentity.identify(
        statusApp: "claude-code", process: process(name: "ssh", argv0: "ssh"), title: "vim notes")
    #expect(identity == ProgramIdentity(kind: .claude, name: "claude"))
    #expect(ProgramIdentity.identify(statusApp: "antigravity", process: process(name: "ssh"), title: nil).kind == .antigravity)
}

@Test func processLabelPrefersScriptThenArgv0ThenName() {
    let script = ProgramIdentity.identify(
        statusApp: nil, process: process(name: "node", argv0: "node", script: "/opt/homebrew/bin/codex"), title: nil)
    #expect(script == ProgramIdentity(kind: .codex, name: "codex"))
    let argv0 = ProgramIdentity.identify(statusApp: nil, process: process(name: "Python", argv0: "/usr/bin/python3"), title: nil)
    #expect(argv0 == ProgramIdentity(kind: .python, name: "python3"))
    // The bare foreground object works as well as the whole result.
    let bare = ProgramIdentity.identify(statusApp: nil, process: ["name": "htop"], title: nil)
    #expect(bare == ProgramIdentity(kind: .top, name: "htop"))
}

@Test func loginShellDropsTheDash() {
    let identity = ProgramIdentity.identify(statusApp: nil, process: process(name: "zsh", argv0: "-zsh"), title: nil)
    #expect(identity == ProgramIdentity(kind: .shell, name: "zsh"))
}

@Test func npmExecIsNode() {
    let identity = ProgramIdentity.identify(
        statusApp: nil, process: process(name: "node", argv0: "npm exec @anthropic-ai/claude-code"), title: nil)
    #expect(identity == ProgramIdentity(kind: .node, name: "npm"))
}

@Test func titleFirstWordWhenNothingElse() {
    #expect(ProgramIdentity.identify(statusApp: nil, process: nil, title: "nvim README.md") == ProgramIdentity(kind: .vim, name: "nvim"))
    #expect(ProgramIdentity.identify(statusApp: "", process: [:], title: "  ").kind == .shell)
}

@Test func emptyInputIsAShell() {
    #expect(ProgramIdentity.identify(statusApp: nil, process: nil, title: nil) == ProgramIdentity(kind: .shell, name: "shell"))
}
