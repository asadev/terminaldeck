import Testing
@testable import TerminalDeckNativeCore

/// 31 Dec: an AI was told "done" for window commands the hidden page took, and Screens was missing in its list.
struct NativeWindowCommandTests {
    @Test func everyMorePageHasACommandThatOpensIt() {
        for page in Sidebar21Pages.standard {
            let id = NativeWindowCommand.id(forPage: page.id)
            #expect(id != nil, "\(page.title) is missing in the list an AI gets")
            #expect(id.flatMap(NativeWindowCommand.of) == .page(page.id))
        }
        #expect(NativeWindowCommand.id(forPage: Sidebar21Pages.screensID) == "view.screens")
        #expect(NativeWindowCommand.id(forPage: "overview") == nil)
    }
    @Test func whatTheNativeWindowOwnsNeverGoesToTheHiddenPage() {
        #expect(NativeWindowCommand.of("view.files") == .page("files"))
        #expect(NativeWindowCommand.of("view.sidebar") == .sidePanel)
        #expect(NativeWindowCommand.of("view.swarm") == .everySession)
        #expect(NativeWindowCommand.of("view.terminal") == .session)
        #expect(NativeWindowCommand.of("session.previous") == .step(-1))
        #expect(NativeWindowCommand.of("pane.close") == .pane("pane.close"))
        // Sheets and settings stay the page's own.
        for id in ["app.help", "app.shortcuts", "app.preferences", "view.menubar", "features.install.git", "nope"] {
            #expect(NativeWindowCommand.of(id) == nil)
        }
    }
    /// A key limited to folders steps over the sessions of his other computers; everybody else steps as before.
    @Test func nextAndPreviousPassOverOtherComputersOnlyForALimitedKey() {
        let a = "11111111-1111-4111-8111-111111111111", b = "22222222-2222-4222-8222-222222222222", far = "machine studio far"
        func step(_ by: Int, _ tabs: [String], _ active: Int?, limited: Bool) -> Int? {
            NativeWindowCommand.step(by, in: tabs, active: active, thisComputerOnly: limited)
        }
        #expect(step(1, [a, far, b], 0, limited: false) == 1)
        #expect(step(1, [a, far, b], 0, limited: true) == 2)
        #expect(step(-1, [a, far, b], 2, limited: true) == 0)
        #expect(step(-1, [a, far, b], 0, limited: false) == 2)
        #expect(step(1, [a, far, b], 1, limited: true) == 2)
        #expect(step(1, [a, far], 0, limited: true) == nil)
        #expect(step(1, [far, a], nil, limited: true) == 1)
        #expect(step(-1, [a, far], nil, limited: true) == 0)
        #expect(step(-1, [a, far], nil, limited: false) == 1)
        #expect(step(1, [a], 0, limited: false) == nil)
        #expect(step(1, [a], nil, limited: false) == 0)
        #expect(step(1, [], nil, limited: false) == nil)
        #expect(step(1, [far], nil, limited: true) == nil)
    }
}
