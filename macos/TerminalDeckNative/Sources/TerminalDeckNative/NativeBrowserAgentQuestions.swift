import Foundation
import WebKit
import TerminalDeckBackend
import TerminalDeckNativeCore

// 26 Dec 2026: browser_page on a window a connected agent opened: it answers the page's own alert, confirm or prompt
// itself, and scripts, the request log and storage stay on pages of this Mac when the window has the person's sign-ins.
extension NativeSafariRuntime {
    /// Answers the question that is up now and waits until the page has the answer. False: none was up that an agent may answer.
    func answerQuestion(_ tab: NativeBrowserTab, accept: Bool, text: String?) async -> Bool {
        guard tab.agentDrives, let id = tab.pageRequests.answerForAgent(accept ? .accept(text) : .dismiss) else { return false }
        _ = await NativeBrowserSignalWait.until(timeout: .seconds(2)) { [weak tab] in
            tab?.pageRequests.questions.contains { $0.id == id } != true
        }
        // A page often asks the next thing right after the first answer.
        await pause(ms: 100)
        return true
    }

    /// The question of the page that this agent can answer now, in the page's own words; null when there is none.
    func questionValue(_ tab: NativeBrowserTab) -> NativeRPCValue {
        guard let question = tab.pageRequests.questions.first, let words = question.words else { return .null }
        return .object([.init("kind", .string(question.kind)), .init("message", .string(words)), .init("site", .string(question.site))])
    }

    /// In front of a script on a window that shares the person's sign-ins; empty on an isolated one.
    func thisMacGuard(_ id: String) -> String { isIsolated(id) ? "" : BrowserAsyncScripts.thisMacOnly }
}
