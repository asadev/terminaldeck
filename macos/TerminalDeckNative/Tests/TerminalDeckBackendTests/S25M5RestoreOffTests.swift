import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 25 Dec: with "Reopen sessions after a restart" off, the saved list keeps the last quit's tabs only.
@Suite("S25 M5: reopening switched off")
struct S25M5RestoreOffTests {
    private static let now: Double = 1_800_000_000_000, hour: Double = 3_600_000
    private func row(_ cwd: String, _ key: String) -> NativeRPCValue {
        .object([.init("cwd", .string(cwd)), .init("provider", .string("shell")), .init("profileId", .null), .init("cols", .number(100)),
                 .init("rows", .number(30)), .init("lastSeenAt", .number(1_000)), .init("tabKey", .string(key))])
    }
    private func start(_ world: BackendFoundationTestsS5SessionsWorld, _ rows: [NativeRPCValue], stamps: [String: Double], reopen: Bool) async throws
        -> (store: NativeStateStore, starter: Restore1110Starter) {
        var state = NativeStateStore.defaults.setting("openSessions", .array(rows))
            .setting(NativeStateStore.openTabsKey, .object(stamps.map { .init($0.key, .number($0.value)) }))
        state = state.setting("preferences", state["preferences"].setting("restoreSessions", .bool(reopen)))
        let store = NativeStateStore(initialState: state, clock: { Self.now })
        try await store.startSessionLedger()
        let starter = Restore1110Starter()
        let context = BackendSessionRestoreContext(readiness: .ready) { device, folder in .init(deviceKey: device, folder: folder) }
        _ = try await BackendSessionRestoreCoordinator(starter: starter, planner: world.planner, store: store, context: context,
            excludedAppWorkingDirectories: [], emit: { _ in }).restore()
        return (store, starter)
    }
    private func keys(_ store: NativeStateStore) async -> Set<String> { Set(await store.getOpenSessions().compactMap { $0["tabKey"].string }) }
    private func stamps(_ store: NativeStateStore) async -> [String: Double] {
        Dictionary((await store.getState()[NativeStateStore.openTabsKey].fields ?? []).compactMap { field in field.value.number.map { (field.key, $0) } },
                   uniquingKeysWith: { first, _ in first })
    }

    @Test func olderQuitsLeaveTheListAndTheLastOneComesBackWhenSwitchedOn() async throws {
        try await BackendFoundationTestsS5SessionsWithWorld { world in
            let last = row(try world.folder("last"), "k-last"), earlier = row(try world.folder("earlier"), "k-earlier")
            let off = try await start(world, [earlier, last], stamps: ["k-last": Self.now, "k-earlier": Self.now - 24 * Self.hour], reopen: false)
            #expect(await off.starter.inputs.isEmpty)
            #expect(await keys(off.store) == ["k-last"])
            let on = try await start(world, await off.store.getOpenSessions(), stamps: await stamps(off.store), reopen: true)
            #expect(await on.starter.inputs.map(\.tabKey) == ["k-last"])
        }
    }
    @Test func onceNewerTabsWereOpenOnlyThoseComeBack() async throws {
        try await BackendFoundationTestsS5SessionsWithWorld { world in
            let last = row(try world.folder("last"), "k-last"), next = row(try world.folder("next"), "k-next")
            let off = try await start(world, [last], stamps: ["k-last": Self.now], reopen: false)
            var kept = await stamps(off.store); kept["k-next"] = Self.now + Self.hour // open at the next quit
            let on = try await start(world, await off.store.getOpenSessions() + [next], stamps: kept, reopen: true)
            #expect(await on.starter.inputs.map(\.tabKey) == ["k-next"])
        }
    }
}
