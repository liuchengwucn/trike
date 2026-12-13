import Testing
import TrikeSession

private func block(window: String? = nil, title: String? = nil, label: String = "shell") -> BlockSummary {
    BlockSummary(id: "block:1", sessionID: "session:a", label: label, owner: .none, windowLabel: window, title: title)
}

@Test func theWindowLabelNamesTheBlockUnlessItIsRexsDefault() {
    #expect(block(window: "lab", title: "vim notes.md").displayName == "lab")
    #expect(block(window: "lab", title: "vim notes.md").subtitle == "vim notes.md")
    #expect(block(window: "统计", title: "统计").subtitle == nil)  // the same: not repeated

    #expect(block(window: "Window 1a2b3c4d", title: "~/src").displayName == "~/src")
    #expect(block(window: "Window 1a2b3c4d", title: "~/src").subtitle == nil)
    #expect(block(window: "Window 1a2b3c4d", title: "").displayName == "shell")
    #expect(block(window: nil, title: nil).displayName == "shell")
    #expect(block(window: "", title: nil, label: "").displayName == "block:1")

    // Only Rex's exact default pattern falls through.
    #expect(BlockSummary.isDefaultWindowLabel("Window 0123abcd"))
    #expect(!BlockSummary.isDefaultWindowLabel("Window 0123ABCD"))
    #expect(!BlockSummary.isDefaultWindowLabel("Window 0123abc"))
    #expect(!BlockSummary.isDefaultWindowLabel("My Window 0123abcd"))
    #expect(block(window: "Window 2", title: "x").displayName == "Window 2")
}

@Test func blankNamesDoNotCount() {
    #expect(block(window: "  ", title: " vim ").displayName == "vim")
    #expect(block(window: " lab ", title: "\n").displayName == "lab")
    #expect(block(window: " lab ", title: "\n").subtitle == nil)
    #expect(block(window: nil, title: nil, label: " ").displayName == "block:1")
}
