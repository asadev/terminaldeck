import Foundation
import Testing
@testable import TerminalDeckNative

@Suite("Cloud view: a redraw never compares the whole Cloud per child")
struct CloudContentsViewCostTests {
    struct Rows: Equatable {
        let values: [Int]
        static func == (lhs: Rows, rhs: Rows) -> Bool {
            Issue.record("A view comparison must not compare its payload")
            return lhs.values == rhs.values
        }
    }

    @Test func childrenShareAnIdentityAndNewContentsAlwaysInvalidateIt() {
        let first = NativeViewSnapshot(Rows(values: Array(0..<20_000)))
        let child = first
        #expect(first == child)
        let next = NativeViewSnapshot(first.value)
        #expect(first != next)
        #expect(child.values.count == 20_000)
        #expect(next.values == first.values)
    }

    @Test func theCloudChildrenUseTheSnapshotInsteadOfStoringAllRows() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let manager = try String(contentsOf: root.appendingPathComponent("Sources/TerminalDeckNative/NativeCloudManager.swift"), encoding: .utf8)
        #expect(!manager.contains("let contents: BackendCloudContents"))
        #expect(manager.components(separatedBy: "let contents: NativeViewSnapshot<BackendCloudContents>").count - 1 == 5)
        let page = try String(contentsOf: root.appendingPathComponent("Sources/TerminalDeckNative/NativeCloudContents.swift"), encoding: .utf8)
        #expect(page.components(separatedBy: "NativeCloudContentsBrowser(model: model, contents: NativeViewSnapshot(contents))").count - 1 == 2)
    }
}
