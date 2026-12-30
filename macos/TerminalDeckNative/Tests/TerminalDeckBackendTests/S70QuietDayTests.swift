import Foundation
import Testing
@testable import TerminalDeckBackend

/// 28 Dec: small speed repairs from a daytime measurement on his Mac; what each one answers stays the same.
@Suite struct S70QuietDayTests {
    @Test func aScreenIsReadIntoTheSameLinesAsBefore() {
        let e = "\u{1B}"
        let screens = ["", "plain", "a\r\nb\rc\n\r\n", "\(e)[38;5;153m╭─── Claude Code v2.1.224 ───╮\(e)[0m\r\n│ ✻ Thinking… caf\u{E9} cafe\u{301} 👩‍👩‍👧 │\r\n❯ go\r\r\n  esc to interrupt",
                       "\(e)]0;title\u{7}❯ one\r\n\(e)(Btwo\u{2028}three\r"]
        for screen in screens {
            // The old way, step by step.
            var text = screen
            for pattern in [#"\x1b\[[0-9;?]*[ -/]*[@-~]"#, #"\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)"#, #"\x1b[()#][0-9A-Za-z]"#, #"\x1b."#] {
                text = text.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
            }
            text = text.replacingOccurrences(of: "\r", with: "\n", options: .literal)
            #expect(Array(BackendCompositionDeckToolsAgentControls.stripAnsi(screen).utf8) == Array(text.utf8))
            #expect(BackendCompositionDeckToolsAgentControls.lines(screen)
                == text.components(separatedBy: "\n").map(BackendSharedText.trim).filter { !$0.isEmpty })
        }
    }

    /// The last name of a path now comes from the path at hand: the same folders stay on this Mac as before.
    @Test func aLookLeavesOutTheSameFolders() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("td-s70-" + UUID().uuidString.lowercased())
        defer { try? FileManager.default.removeItem(at: root) }
        let key = CloudProjectFoldersRules.key(projectId: "project-deck")
        for path in ["a.md", "Build/out.o", "notes/Node_Modules/x.js", "notes/build notes/kept.md", "tools/checkout/.git/HEAD", "tools/checkout/main.swift",
                     "tools/worktree/.git", "tools/worktree/main.swift", "tools/.hidden/kept.txt"] {
            let file = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(path.utf8).write(to: file)
        }
        let walk = CloudFolderWalk.run(CloudFolderRoots(many: [key: root]), kind: .projectFolders)
        #expect(Set(walk.files.keys) == Set(["a.md", "notes/build notes/kept.md", "tools/.hidden/kept.txt"].map { key + "/" + $0 }))
        #expect(walk.excludedPaths.isSuperset(of: ["Build", "notes/Node_Modules", "tools/checkout", "tools/worktree"].map { key + "/" + $0 }))
        #expect(walk.reliable)
    }
}
