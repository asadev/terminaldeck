import Testing
@testable import TerminalDeckNativeCore

@Suite
struct ReleaseAiAppsGrantViewTests {
    @Test func fullControlRowsUseTheirSavedTasksAndApprovalValues() throws {
        let payload = #"{"keys":[{"id":"lark","name":"Lark Connector","level":"full","askFirst":true,"tasks":false},{"id":"quartz","name":"Quartz Connector","level":"full","askFirst":false,"tasks":true}],"internet":{},"local":{},"folders":[]}"#
        let keys = try #require(AiAppsState.from(CodingAIJSON.parse(payload))).keys
        #expect(keys.map(\.tasks) == [false, true])
        #expect(keys.map(\.askFirst) == [true, false])
    }
}
