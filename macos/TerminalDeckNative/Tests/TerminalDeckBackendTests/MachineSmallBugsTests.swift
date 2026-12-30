import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

struct MachineSmallBugsTests {
    @Test func sessionReadsShareADeadlineAndKeepCompletedFields() async {
        let start = ContinuousClock.now
        let result = await BackendMachineMCP.readTogether([
            ("controls", { .string("ready") }),
            ("login", { try await Task.sleep(for: .milliseconds(10)); return .string("signed in") }),
            ("plan", { try await Task.sleep(for: .seconds(5)); return .number(1) }),
            ("context", { try await Task.sleep(for: .seconds(5)); return .number(2) })
        ], milliseconds: 100)
        #expect(result["controls"] == .string("ready"))
        #expect(result["login"] == .string("signed in"))
        #expect(result["plan"] == nil && result["context"] == nil)
        #expect(start.duration(to: .now) < .seconds(1))
    }

    @Test func completedReadsDoNotWaitForTheDeadline() async {
        let start = ContinuousClock.now
        let result = await BackendMachineMCP.readTogether([("screen", { .string("text") })], milliseconds: 5000)
        #expect(result["screen"] == .string("text"))
        #expect(start.duration(to: .now) < .seconds(1))
    }

    @Test func onlyDiscoveryReceiveTimeoutMeansCodeNotFound() {
        let timeout = NativeRPCError(code: "machine-timeout", message: "Timed out")
        #expect(BackendMachineCoordinator.discoveryFailure(timeout).code == "pair-not-found")
        let unreachable = NativeRPCError(code: "pair-unreachable", message: "Offline")
        #expect(BackendMachineCoordinator.discoveryFailure(unreachable).code == "pair-unreachable")
        #expect(BackendMachineCoordinator.discoveryFailure(URLError(.cannotConnectToHost)).code == "pair-unreachable")
        #expect(BackendMachineCoordinator.discoveryFailure(NativeRPCError.malformed("Bad offer")).code == "pair-unreachable")
    }

    /// A key limited to folders is confined to this Mac: every machines.* tool asks this first.
    @Test func aKeyLimitedToFoldersCannotUseTheOtherComputers() throws {
        let limited = BackendDeckCoreSecurityCaller(kind: .key, tiers: [.read, .act], keyID: "key", folders: ["/work/site"])
        #expect(!limited.reachesOtherComputers)
        #expect(throws: NativeRPCError.self) { try limited.requireOtherComputers() }
        try BackendDeckCoreSecurityCaller(kind: .key, tiers: [.read, .act], keyID: "key").requireOtherComputers()
        try BackendDeckCoreSecurityCaller.local.requireOtherComputers()
        let session = BackendDeckCoreSecurityCaller(kind: .session, tiers: [.read, .act], sessionID: "s")
        #expect(throws: NativeRPCError.self) { try session.requireOtherComputers() }
    }

    /// A Mac paired by code that is also on the account: one row, unless the sign-in link shows more than the paired one.
    @Test func aComputerPairedAndOnTheAccountIsListedOnce() {
        func view(pairedState: String = "online", pairedSessions: [String] = ["s1"]) -> NativeRPCValue {
            func link(_ id: String, _ state: String, _ sessions: [String]) -> NativeRPCValue {
                .object([.init("id", .string(id)), .init("state", .string(state)), .init("folders", .null), .init("capabilities", .array([.string("create")])),
                         .init("sessions", .array(sessions.map { .object([.init("id", .string($0))]) }))])
            }
            return .object([.init("machines", .array([
                .object([.init("id", .string("ROOM")), .init("hostId", .string("ROOM"))]),
                .object([.init("id", .string("reach-a")), .init("reach", .bool(true)), .init("hostId", .string("ROOM"))]),
                .object([.init("id", .string("reach-b")), .init("reach", .bool(true)), .init("hostId", .string("OTHER"))])])),
                .init("links", .array([link("ROOM", pairedState, pairedSessions), link("reach-a", "online", ["s1"]), link("reach-b", "online", [])]))])
        }
        func ids(_ view: NativeRPCValue) -> [String] { (BackendMachineMCP.eachOnce(view)["machines"].elements ?? []).compactMap { $0["id"].string } }
        #expect(ids(view()) == ["ROOM", "reach-b"])
        #expect(ids(view(pairedState: "error")) == ["ROOM", "reach-a", "reach-b"])
        #expect(ids(view(pairedSessions: [])) == ["ROOM", "reach-a", "reach-b"])
    }
}
