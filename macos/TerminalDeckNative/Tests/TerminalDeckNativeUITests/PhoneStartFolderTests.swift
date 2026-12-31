import XCTest
import TerminalDeckBackend
import TerminalDeckNativeCore
@testable import TerminalDeckNative

/// 27 Oct walk (g): a start from the person's own phone is the Mac's last folder too, as its New session dialog's is.
final class PhoneStartFolderTests: XCTestCase {
    func testAPhoneStartIsTheMacsLastFolder() throws {
        let suite = "td-phone-start-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        NativePhoneStart.rememberFolder("/Users/someone/Projects/App", defaults: defaults)
        XCTAssertEqual(defaults.string(forKey: NativeNewSessionEffects.lastFolderKey), "/Users/someone/Projects/App")
        // Never a relative, multi-line or oversized path: the last good folder stays.
        for unusable in ["Projects/App", "/a\nb", "/" + String(repeating: "x", count: 1100)] {
            NativePhoneStart.rememberFolder(unusable, defaults: defaults)
            XCTAssertEqual(defaults.string(forKey: NativeNewSessionEffects.lastFolderKey), "/Users/someone/Projects/App")
        }
    }

    /// A guest limited to some logins starts only as one of them, whether it names one or leaves it to the Mac.
    func testALimitedDeviceStartsOnlyAsALoginSharedWithIt() async throws {
        func login(_ named: String?, _ logins: [String]?, usual: String = "login-b", provider: String = "claude") async throws -> String? {
            var input = BackendCreateSessionInput(cwd: "/Projects/Phone", provider: provider)
            input.profileId = named
            return try await NativePhoneStart.sharedLogin(input, logins: logins) { channel, _ in
                switch channel {
                case "profiles:resolve": return .object([.init("id", .string(usual))])
                case "profiles:list": return .object([.init("profiles", .array(["login-a", "login-b"].map {
                    .object([.init("id", .string($0)), .init("name", .string($0)), .init("provider", .string("claude"))]) }))])
                default: throw NativeRPCError(code: "unavailable", message: "not in this test")
                }
            }
        }
        func refused(_ named: String?, _ logins: [String]) async -> Bool {
            do { _ = try await login(named, logins); return false } catch { return (error as? NativeRPCError)?.code == "unauthorized" }
        }
        let own = try await login("login-b", nil), ownDefault = try await login(nil, nil)
        XCTAssertEqual(own, "login-b", "no list: as picked"); XCTAssertNil(ownDefault)
        let given = try await login("login-a", ["login-a"])
        XCTAssertEqual(given, "login-a")
        let other = await refused("login-b", ["login-a"]), none = await refused(nil, [])
        XCTAssertTrue(other, "a login that is not shared"); XCTAssertTrue(none, "the Mac's default is not shared and nothing else is")
        let instead = try await login(nil, ["login-a"]), sameDefault = try await login(nil, ["login-b"])
        XCTAssertEqual(instead, "login-a", "the shared login, not the Mac's own default"); XCTAssertNil(sameDefault)
        let system = try await login(nil, [], usual: "system"), shell = try await login(nil, [], provider: "shell")
        XCTAssertNil(system, "its own home folder there"); XCTAssertNil(shell)
    }

    func testThePhonesNewSessionListsShellOnceAndKeepsSavedLogins() async throws {
        let lists = await NativePhoneStart.choices(folder: nil) { channel, _ in
            switch channel {
            case "providers:detect":
                return .object([.init("claude", .bool(true)), .init("codex", .bool(true)), .init("gemini", .bool(false)), .init("shell", .bool(true))])
            case "profiles:list":
                return .object([.init("profiles", .array([
                    .object([.init("id", .string("system")), .init("name", .string("Default")), .init("provider", .string("claude")), .init("system", .bool(true))]),
                    .object([.init("id", .string("kept-1")), .init("name", .string("app@example.com (second copy)")), .init("provider", .string("claude"))]),
                    .object([.init("id", .string("kept-2")), .init("name", .string("App@example.com")), .init("provider", .string("claude"))]),
                    .object([.init("id", .string("codex-1")), .init("name", .string("app@example.com")), .init("provider", .string("codex"))])])),
                    .init("vault", .object([.init("kept-1", .object([.init("keptBy", .string("app"))])), .init("kept-2", .object([.init("keptBy", .string("app"))])),
                                            .init("codex-1", .object([.init("keptBy", .string("app"))]))]))])
            default: throw NativeRPCError(code: "unavailable", message: "not in this test")
            }
        }
        let providers = (lists["providers"].elements ?? []).compactMap { $0["id"].string }
        XCTAssertEqual(providers.filter { $0 == "shell" }.count, 1, "Shell once")
        XCTAssertEqual(Set(providers).count, providers.count, "every AI once")
        XCTAssertEqual((lists["accounts"].elements ?? []).compactMap { $0["id"].string }, ["system", "kept-1", "kept-2", "codex-1"])
    }

    func testThePhonesNewSessionAccountsUseTheMacsLiveSignInFacts() async throws {
        let live: [String: String] = ["system": "app@example.com", "kept-1": "new@example.com", "kept-2": "app@example.com", "codex-1": "app@example.com"]
        let lists = await NativePhoneStart.choices(folder: nil) { channel, arguments in
            switch channel {
            case "providers:detect": return .object([.init("claude", .bool(true)), .init("codex", .bool(true))])
            case "profiles:list":
                return .object([.init("profiles", .array([
                    .object([.init("id", .string("system")), .init("name", .string("Default")), .init("provider", .string("claude")), .init("system", .bool(true))]),
                    .object([.init("id", .string("kept-1")), .init("name", .string("app@example.com (second copy)")), .init("provider", .string("claude"))]),
                    .object([.init("id", .string("kept-2")), .init("name", .string("app@example.com (second copy)")), .init("provider", .string("claude"))]),
                    .object([.init("id", .string("codex-1")), .init("name", .string("app@example.com")), .init("provider", .string("codex"))])]))])
            case "profiles:signin":
                let id = arguments.first?.string ?? ""
                return .object([.init("state", .string("signed-in")), .init("account", live[id].map(NativeRPCValue.string) ?? .null), .init("detail", .string("Signed in."))])
            case "profiles:effective":
                return arguments.first?["provider"].string == "claude" ? .object([.init("accountId", .string("kept-2"))]) : .object([])
            default: throw NativeRPCError(code: "unavailable", message: "not in this test")
            }
        }
        let rows = lists["accounts"].elements ?? []
        XCTAssertEqual(rows.compactMap { $0["id"].string }, ["system", "kept-1", "codex-1"], "two Claude sign-in folders for one account fold just as in Settings")
        XCTAssertEqual(rows.compactMap { $0["name"].string }, ["app", "new", "app"])
        let claude = (lists["providers"].elements ?? []).first { $0["id"].string == "claude" }
        XCTAssertEqual(claude?["defaultAccount"].string, "system")
        XCTAssertEqual(lists["accountAliases"]["kept-2"].string, "system")
    }
}
