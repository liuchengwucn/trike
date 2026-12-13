#if DEBUG
    import Foundation
    import TrikeSession

    /// A made-up repository for `TRIKE_DEBUG_SCREEN=changes|diff` without a window: git's own
    /// output (status, diffs, log) run through the same parsers as a live run, with the cases the
    /// screens must survive: long paths, many files, a large diff, intraline changes, tabs, wide
    /// characters, a rename, a deletion, a binary file and a missing newline.
    enum ChangesFixture {
        /// The fixture shows: a changes screen without a window to run git for.
        static var isActive: Bool {
            let launch = DebugLaunch.current
            return (launch.screen == .changes || launch.screen == .diff) && launch.openWindowID == nil
        }

        /// The session and block IDs of the fixture's sheet (nothing is sent for them).
        static let id = "debug-changes"
        static let root = "/Users/demo/Projects/lumen"

        static func state() async -> ChangesModel.State {
            let options = DebugLaunch.current.changes
            if options["loading"] != nil {
                try? await Task.sleep(for: .seconds(3600))
                return .loading
            }
            switch options["error"] {
            case "norepo": return .failed(.notARepository)
            case "nogit": return .failed(.gitMissing)
            case "timeout": return .failed(.timedOut)
            case "missing": return .failed(.directoryMissing)
            case "failed": return .failed(.failed(FileTransfer.Reason.connectionLost))
            case "folder": return .failed(.failed(ChangesModel.folderUnknown))
            default: break
            }
            let clean = options["clean"] != nil
            var records = statusRecords
            if clean { records = Array(records.prefix(4)) }
            if options["conflict"] != nil, !clean { records.append(conflict) }
            let status = GitParse.status(porcelainV2Z: Data(records.map { $0 + "\0" }.joined().utf8))
            return .loaded(
                ChangesSnapshot(
                    root: root, status: status,
                    unstaged: clean ? [] : GitParse.diff(unstagedDiff),
                    staged: clean ? [] : GitParse.diff(stagedDiff),
                    commits: GitParse.log(Data(log.utf8)),
                    truncated: options["truncated"] != nil))
        }

        static func show(commit: String) async throws -> CommitChanges {
            CommitChanges(
                files: GitParse.diff(stagedDiff), truncated: DebugLaunch.current.changes["truncated"] != nil)
        }

        // MARK: status

        private static let h = String(repeating: "a", count: 40)
        private static let longPath =
            "Sources/Lumen/Features/Settings/Appearance/AppearanceSettingsViewController+Accessibility.swift"

        private static let statusRecords = [
            "# branch.oid \(h)",
            "# branch.head feature/offline-sync",
            "# branch.upstream origin/feature/offline-sync",
            "# branch.ab +2 -1",
            "1 .M N... 100644 100644 100644 \(h) \(h) Package.resolved",
            "1 .M N... 100644 100644 100644 \(h) \(h) README.md",
            "1 .M N... 100644 100644 100644 \(h) \(h) Resources/Assets.xcassets/AppIcon.appiconset/icon-1024.png",
            "1 .M N... 100644 100644 100644 \(h) \(h) Resources/web/app.min.js",
            "1 .M N... 100644 100644 100644 \(h) \(h) \(longPath)",
            "1 .M N... 100644 100644 100644 \(h) \(h) Sources/Lumen/Generated/Strings.swift",
            "1 A. N... 000000 100644 100644 \(h) \(h) Sources/Lumen/Sync/ConflictResolver.swift",
            "1 MM N... 100644 100644 100644 \(h) \(h) Sources/Lumen/Sync/SyncEngine.swift",
            "1 .D N... 100644 100644 000000 \(h) \(h) Tests/LumenTests/LegacyMigrationTests.swift",
            "2 R. N... 100644 100644 100644 \(h) \(h) R87 docs/architecture.md",
            "docs/design.md",
            "? Sources/Lumen/Sync/Experimental/",
            "? notes/todo.txt",
            "? scratch.swift",
        ]

        private static let conflict =
            "u UU N... 100644 100644 100644 100644 \(h) \(h) \(h) Sources/Lumen/App/AppDelegate.swift"

        // MARK: diffs

        private static let stagedDiff = #"""
            diff --git a/Sources/Lumen/Sync/ConflictResolver.swift b/Sources/Lumen/Sync/ConflictResolver.swift
            new file mode 100644
            index 0000000..3b18e51
            --- /dev/null
            +++ b/Sources/Lumen/Sync/ConflictResolver.swift
            @@ -0,0 +1,18 @@
            +import Foundation
            +
            +/// Picks the winner when the same note changed on two devices.
            +struct ConflictResolver {
            +    enum Outcome: Equatable {
            +        case keepLocal, keepRemote, merge(String)
            +    }
            +
            +    func resolve(local: Note, remote: Note) -> Outcome {
            +        if local.body == remote.body { return .keepRemote }
            +        if local.updatedAt > remote.updatedAt.addingTimeInterval(5) { return .keepLocal }
            +        guard let merged = ThreeWayMerge.merge(base: local.base, local.body, remote.body) else {
            +            return .keepRemote
            +        }
            +        return .merge(merged)
            +    }
            +}
            +
            diff --git a/Sources/Lumen/Sync/SyncEngine.swift b/Sources/Lumen/Sync/SyncEngine.swift
            index 9a1c2f0..e44b7d3 100644
            --- a/Sources/Lumen/Sync/SyncEngine.swift
            +++ b/Sources/Lumen/Sync/SyncEngine.swift
            @@ -12,8 +12,9 @@ final class SyncEngine {
                 private let store: NoteStore
                 private let client: SyncClient
            -    private var retryDelay: TimeInterval = 2
            +    private var retryDelay: Duration = .seconds(2)
            +    private let resolver = ConflictResolver()
                 private var pending: [Note.ID] = []

                 init(store: NoteStore, client: SyncClient) {
                     self.store = store
                     self.client = client
            @@ -48,6 +49,6 @@ final class SyncEngine {
                     for id in pending {
                         guard let note = store.note(id) else { continue }
            -            try await client.upload(note, overwrite: true)
            +            try await client.upload(note, overwrite: false)
                     }
                     pending.removeAll()
                 }
            diff --git a/docs/design.md b/docs/architecture.md
            similarity index 87%
            rename from docs/design.md
            rename to docs/architecture.md
            index 51c2a7e..0be4f11 100644
            --- a/docs/design.md
            +++ b/docs/architecture.md
            @@ -1,4 +1,4 @@
            -# Lumen design
            +# Lumen architecture

             Notes live in a local SQLite store and sync through a small HTTP service.
             Each device keeps a queue of pending changes and retries with backoff.

            """#

        private static var unstagedDiff: String {
            #"""
            diff --git a/Package.resolved b/Package.resolved
            index 1f0e2d3..8c4b5a6 100644
            --- a/Package.resolved
            +++ b/Package.resolved
            @@ -14,7 +14,7 @@
                   "kind" : "remoteSourceControl",
                   "location" : "https://github.com/apple/swift-collections",
                   "state" : {
            -        "revision" : "671108c96644956dddcd89dd59c203dcdb36cec7",
            -        "version" : "1.1.4"
            +        "revision" : "c1805596154bb3a265fd91b8ac0c4433b4348fb0",
            +        "version" : "1.2.0"
                   }
                 },
            diff --git a/README.md b/README.md
            index 4d2e0a1..b7c9e33 100644
            --- a/README.md
            +++ b/README.md
            @@ -1,8 +1,9 @@
             # Lumen

            -A quiet notes app for iPhone and Mac.
            +A quiet notes app for iPhone, iPad and Mac — 安静的笔记应用 📝

             | Command	| What it does	|
             |---	|---	|
            -| `make test`	| Runs the unit tests	|
            +| `make test`	| Runs the unit and UI tests	|
            +| `make lint`	| Checks formatting	|
            -Licensed under the MIT license.
            \ No newline at end of file
            +Licensed under the MIT license. See LICENSE for the full text and the third-party notices.
            \ No newline at end of file
            diff --git a/Resources/Assets.xcassets/AppIcon.appiconset/icon-1024.png b/Resources/Assets.xcassets/AppIcon.appiconset/icon-1024.png
            index 2c1d0b9..7a6e8f1 100644
            Binary files a/Resources/Assets.xcassets/AppIcon.appiconset/icon-1024.png and b/Resources/Assets.xcassets/AppIcon.appiconset/icon-1024.png differ
            diff --git a/\#(longPath) b/\#(longPath)
            index 77aa001..77aa002 100644
            --- a/\#(longPath)
            +++ b/\#(longPath)
            @@ -31,6 +31,8 @@ extension AppearanceSettingsViewController {
                 override func viewDidLoad() {
                     super.viewDidLoad()
            -        fontSizeSlider.accessibilityLabel = NSLocalizedString("Font size", comment: "The slider that sets the text size of every note")
            +        fontSizeSlider.accessibilityLabel = String(localized: "Text size", comment: "The slider that sets the text size of every note in the list and the editor")
            +        fontSizeSlider.accessibilityValue = formatter.string(from: NSNumber(value: settings.fontSize))
            +        fontSizeSlider.accessibilityTraits.insert(.adjustable)
                     themePicker.accessibilityHint = NSLocalizedString("Changes the colors", comment: "")
                 }
             }

            """# + generated + minified + #"""
            diff --git a/Sources/Lumen/Sync/SyncEngine.swift b/Sources/Lumen/Sync/SyncEngine.swift
            index e44b7d3..f0a9c18 100644
            --- a/Sources/Lumen/Sync/SyncEngine.swift
            +++ b/Sources/Lumen/Sync/SyncEngine.swift
            @@ -60,6 +60,7 @@ final class SyncEngine {
                 func scheduleRetry() {
                     Task {
                         try await Task.sleep(for: retryDelay)
            +            retryDelay = min(retryDelay * 2, .seconds(60))
                         await flush()
                     }
                 }
            diff --git a/Tests/LumenTests/LegacyMigrationTests.swift b/Tests/LumenTests/LegacyMigrationTests.swift
            deleted file mode 100644
            index 5e6f7a8..0000000
            --- a/Tests/LumenTests/LegacyMigrationTests.swift
            +++ /dev/null
            @@ -1,9 +0,0 @@
            -import XCTest
            -@testable import Lumen
            -
            -final class LegacyMigrationTests: XCTestCase {
            -    func testMigratesVersion1Store() throws {
            -        let store = try NoteStore.openLegacy(fixture: "v1.sqlite")
            -        XCTAssertEqual(store.notes.count, 42)
            -    }
            -}

            """#
        }

        /// A minified script whose one line (12,000 characters) changed: the cut-off tail.
        private static var minified: String {
            let path = "Resources/web/app.min.js"
            let body = (0..<600).map { "f\($0)()" }.joined(separator: ";")
            return "diff --git a/\(path) b/\(path)\nindex 2a2a2a2..3b3b3b3 100644\n--- a/\(path)\n+++ b/\(path)\n"
                + "@@ -1 +1 @@\n-" + String(repeating: "var a=1;" + body, count: 2) + "\n+"
                + String(repeating: "var b=2;" + body, count: 2) + "\n"
        }

        /// A generated strings file with a few hundred changed lines in four hunks: a large diff.
        private static var generated: String {
            let path = "Sources/Lumen/Generated/Strings.swift"
            var text = "diff --git a/\(path) b/\(path)\nindex 0c0c0c0..1d1d1d1 100644\n--- a/\(path)\n+++ b/\(path)\n"
            var old = 1
            for hunk in 0..<4 {
                let count = 200
                text += "@@ -\(old),\(count + 5) +\(old),\(count + 5) @@ enum L10n {\n"
                text += "     // MARK: - Part \(hunk + 1)\n \n"
                for line in 0..<(count / 2) {
                    let n = hunk * 1000 + line
                    text += "-    static let key\(n) = tr(\"Localizable\", \"screen.\(n).title\", fallback: \"Title \(n)\")\n"
                }
                for line in 0..<(count / 2) {
                    let n = hunk * 1000 + line
                    text += "+    static let key\(n) = tr(\"Localizable\", \"screen.\(n).heading\", fallback: \"Heading \(n)\")\n"
                }
                for line in 0..<(count / 2) {
                    text += "     static let shared\(hunk)_\(line) = tr(\"Common\", \"shared.\(line)\")\n"
                }
                text += " \n     // MARK: -\n \n"
                old += 400
            }
            return text
        }

        // MARK: log

        private static var log: String {
            let now = Date().timeIntervalSince1970
            let commits: [(String, String, TimeInterval)] = [
                ("Sync: retry with exponential backoff up to a minute", "Mira Chen", 25 * 60),
                ("Add a conflict resolver for notes edited on two devices at once", "Mira Chen", 3 * 3600),
                ("Merge branch 'main' into feature/offline-sync", "Jonas Berg", 20 * 3600),
                ("修复：iPad 分屏时编辑器的工具栏被遮住", "李安", 2 * 86400),
                (
                    "Settings: make every control in the appearance screen reachable and described for VoiceOver, including the theme picker and the text size slider",
                    "Jonas Berg", 4 * 86400
                ),
                ("Bump swift-collections to 1.2.0", "dependabot[bot]", 6 * 86400),
                ("Docs: rename design.md to architecture.md", "Mira Chen", 9 * 86400),
                ("Initial commit", "Mira Chen", 40 * 86400),
            ]
            return commits.enumerated().map { index, commit in
                let hash = String(repeating: String(index + 1, radix: 16), count: 40)
                return "\(hash)\u{1f}\(commit.1)\u{1f}\(Int(now - commit.2))\u{1f}\(commit.0)\u{1e}\n"
            }.joined()
        }
    }
#endif
