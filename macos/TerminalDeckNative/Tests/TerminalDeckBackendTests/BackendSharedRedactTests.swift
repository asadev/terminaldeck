import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

final class BackendSharedRedactTests: XCTestCase {
    private let options = BackendSharedRedactOptions(home: "/Users/testuser", username: "testuser")
    func testStructureWeakPasswordsAndKnownShapes() {
        for text in ["password=hunter2", "\"apiKey\": \"hunter2\"", "GITHUB_TOKEN='hunter2'", "Cookie: session=abc; theme=dark", "Authorization: Bearer correcthorsebatterystaple"] {
            let redacted = BackendSharedRedact.redact(text, options: options)
            XCTAssertTrue(redacted.contains("[redacted]")); XCTAssertFalse(redacted.contains("hunter2")); XCTAssertFalse(redacted.contains("session=abc")); XCTAssertFalse(redacted.contains("correcthorsebatterystaple"))
        }
        let token = "ghp_" + String(repeating: "AbCd0123", count: 4)
        XCTAssertFalse(BackendSharedRedact.redact("calling \(token) now").contains(token))
        XCTAssertFalse(BackendSharedRedact.redact("é" + token).contains(token))
        XCTAssertEqual(BackendSharedRedact.redact("https://asad:hunter2@github.com/acme/repo.git", options: options), "https://[redacted]@github.com/acme/repo.git")
        let pem = "-----BEGIN RSA PRIVATE KEY-----\nprivate bytes\n-----END RSA PRIVATE KEY-----"
        XCTAssertFalse(BackendSharedRedact.redact(pem).contains("private bytes"))
    }
    func testIdentityAndIdempotence() {
        XCTAssertEqual(BackendSharedRedact.redact("/Users/testuser/Projects/terminaldeck", options: options), "~/Projects/terminaldeck")
        XCTAssertEqual(BackendSharedRedact.redact("/Users/other/Logs", options: options), "/Users/<user>/Logs")
        XCTAssertEqual(BackendSharedRedact.redact("C:\\Users\\Asad\\AppData", options: options), "C:\\Users\\<user>\\AppData")
        XCTAssertEqual(BackendSharedRedact.redact("testuser@Mac-mini ~ %", options: options), "<user>@Mac-mini ~ %")
        XCTAssertEqual(BackendSharedRedact.redact("apple pie recipe", options: .init(home: "/Users/apple", username: "apple")), "apple pie recipe")
        let once = BackendSharedRedact.redact("password=hunter2\n/Users/testuser/.claude/file", options: options)
        XCTAssertEqual(BackendSharedRedact.redact(once, options: options), once)
        XCTAssertGreaterThan(BackendSharedRedact.redactWithCount("password=hunter2\n/Users/testuser/.claude/file", options: options).count, 1)
        XCTAssertEqual(BackendSharedRedact.redact("/Users/testuser/project password=hunter2", options: .init(keepIdentity: true)), "/Users/testuser/project password=[redacted]")
    }
    func testEntropyPreservesPathsProseAndUUIDs() {
        XCTAssertFalse(BackendSharedRedact.looksSecret("3f2504e0-4f89-11d3-9a0c-0305e82c3301"))
        XCTAssertFalse(BackendSharedRedact.looksSecret(String(repeating: "a", count: 40) + "1"))
        XCTAssertTrue(BackendSharedRedact.looksSecret("1a2b3c4d5e6f708192a3b4c5d6e7f80918273645"))
        for text in ["/usr/local/lib/node_modules/terminaldeck/dist/index2", "Claude Code 2.4.17 (Electron 41.10.5, node 22.9.0)", "author: Ada Lovelace <ada@example.com>", "git status found 3 modified files"] { XCTAssertEqual(BackendSharedRedact.redact(text, options: options), text) }
    }
    // U17 (#273): the former copies now are the shared rule, so their fixtures give the same output.
    func testFormerCopiesGiveTheSharedRulesOutput() {
        func obj(_ fields: [(String, NativeRPCValue)]) -> NativeRPCValue { .object(fields.map { .init($0.0, $0.1) }) }
        let value = obj([("token", .string("secret")), ("credentialsRetained", .bool(true)), ("nested", .array([obj([("api_key", .string("hidden")), ("name", .string("Work"))])]))])
        let shared = BackendSharedRedact.withoutSecrets(value)
        XCTAssertEqual(BackendDeckToolsSessionsRules.withoutSecrets(value), shared)
        XCTAssertEqual(BackendDeckCoreEventsRedaction.withoutSecrets(value), shared)
        XCTAssertEqual(shared["token"], .string("[withheld]")); XCTAssertEqual(shared["credentialsRetained"], .bool(true))
        XCTAssertEqual(shared["nested"].elements?.first?["api_key"], .string("[withheld]"))
        let memory = BackendSharedRedactOptions(keepIdentity: true, marker: DeckMemoryRedaction.marker)
        for text in ["Log in with password: hunter2secret9 and the key ghp_abcdefghijklmnopqrstuvwxyz0123456789.", "token=abc123def456ghi [private] ship it"] {
            XCTAssertEqual(DeckMemoryRedaction.redacted(text), BackendSharedRedact.redact(text, options: memory))
        }
        for text in ["password=hunter2", "Authorization: Bearer correcthorsebatterystaple", "/Users/testuser/project password=hunter2"] {
            XCTAssertEqual(BackendDeckCoreEventsRedaction.redact(text), BackendSharedRedact.redact(text, options: .init(keepIdentity: true)))
        }
        // Memory's own pattern is kept: a name written with a space, and an already hidden value is left alone.
        XCTAssertEqual(DeckMemoryRedaction.redacted("api key: abcd1234efgh"), "api key: " + DeckMemoryRedaction.marker)
        XCTAssertEqual(DeckMemoryRedaction.redacted("token: " + DeckMemoryRedaction.marker), "token: " + DeckMemoryRedaction.marker)
    }
    // #676: every fixed expression is compiled once; later calls reuse the same objects.
    func testCompiledRulesAreReusedAcrossCalls() {
        let first = BackendSharedRedact.compiledRules
        _ = BackendSharedRedact.redact("password=hunter2 ghp_" + String(repeating: "AbCd0123", count: 4), options: options)
        _ = DeckMemoryRedaction.forSharing("token=abc123def456ghi")
        let second = BackendSharedRedact.compiledRules
        XCTAssertFalse(first.isEmpty); XCTAssertEqual(first.count, second.count)
        XCTAssertTrue(zip(first, second).allSatisfy { $0 === $1 })
    }
    // What may travel to the Cloud: ordinary words are no secret, a value that looks like a key still is.
    func testOrdinaryProseIsNoKnownSecret() {
        for text in ["This page gives basic information about token validation and bearer authentication.", "Send Authorization: Bearer <your-token> with each call.",
                     "Authorization: Bearer YOUR_ACCESS_TOKEN_HERE", "{\"password\": \"Password\", \"tokenType\": \"Bearer\"}", "const tokenType = 'Bearer'",
                     "\"oauth2_access_token_label\": \"Your token\"", "\"password\": \"At least 8 characters\"", "resetPassword: '/reset/2'", "\"api_key\": \"${API_KEY_1}\"", "Cookie: the browser sends it by itself."] {
            XCTAssertFalse(BackendSharedRedact.containsKnownSecret(text), text)
        }
        let key = "a1b2c3d4" + "e5f6g7h8"
        for text in ["Authorization: Bearer " + key, "{\"Authorization\": \"Basic " + key + "\"}", "API_KEY = \"" + key + "\"", "Use token " + key + " here",
                     "Basic information first, then token validation, then Bearer " + key, "Bearer abcdefghijkl" + "mnopqrstuv", "Log in with password: hunter2" + "secret9",
                     "{\"password\": \"hunter" + "2!\"}", "DB_PASSWORD='hunter" + "2x'", "{\"clientSecret\":\"x9!kd83\"}",
                     "https://asad:hunter2@github.com/acme/repo.git", "-----BEGIN PRIVATE KEY-----x-----END PRIVATE KEY-----"] {
            XCTAssertTrue(BackendSharedRedact.containsKnownSecret(text), text)
        }
    }
    func testOrdinaryWordsAndCodeStayReadable() {
        let keep = BackendSharedRedactOptions(home: "/Users/testuser", username: "testuser", keepIdentity: true)
        for text in ["We use basic authentication here.", "Token validation comes first, bearer validation.", "max_tokens: 4096, tokens = 120", "const token = await getToken()",
                     "secret: true", "PWD=/Users/testuser/Projects/app2 ls"] {
            XCTAssertEqual(BackendSharedRedact.redact(text, options: keep), text)
        }
        let mixed = "QWxhZGRp" + "bjpvcGVu"
        for (text, secret) in [("Basic " + mixed, mixed), ("bearer swordfish99", "swordfish99"), ("password=trueblue", "trueblue"), ("token=12345678", "12345678"),
                               ("pwd=/Users/x", "/Users/x"), ("tokens: abc123def456", "abc123def456"), ("secret = awaiting", "awaiting")] {
            XCTAssertFalse(BackendSharedRedact.redact(text, options: keep).contains(secret), text)
        }
    }
    func testOneLongDashedStringIsReadInReasonableTime() {
        let long = String(repeating: "ab-", count: 100_000)
        let started = Date()
        let output = BackendSharedRedact.redact(long + " MY_APP.api_token.value=hunter2", options: options)
        XCTAssertFalse(BackendSharedRedact.containsKnownSecret(long))
        XCTAssertLessThan(Date().timeIntervalSince(started), 30)
        XCTAssertFalse(output.contains("hunter2")); XCTAssertTrue(output.hasPrefix("ab-ab-"))
        XCTAssertTrue(BackendSharedRedact.isSecretKey(String(repeating: "A", count: 200) + "_TOKEN"), "a whole name of any length still counts")
    }
    func testEnvironmentAndNestedSecretValues() {
        XCTAssertEqual(BackendSharedRedact.secretsFromEnv(["MY_API_TOKEN": "swordfish99xyz", "PATH": "/usr/bin", "DEBUG_TOKEN": "1"]), ["swordfish99xyz"])
        XCTAssertEqual(BackendSharedRedact.secretEnvNames(["GITHUB_TOKEN": "x", "PATH": "/usr/bin"]), ["GITHUB_TOKEN"])
        let value = NativeRPCValue.object([.init("token", .number(12345678)), .init("apiKey", .object([.init("nested", .bool(true))])), .init("theme", .string("dark"))])
        let output = BackendSharedRedact.redactValue(value)
        XCTAssertEqual(output["token"], .string("[redacted]")); XCTAssertEqual(output["apiKey"], .string("[redacted]")); XCTAssertEqual(output["theme"], .string("dark"))
        let shared = NSDictionary(dictionary: ["theme": "dark"])
        let foundation = BackendSharedRedact.redactFoundation(NSDictionary(dictionary: ["a": shared, "b": shared])) as? [String: Any]
        XCTAssertEqual((foundation?["a"] as? [String: String])?["theme"], "dark")
        XCTAssertEqual((foundation?["b"] as? [String: String])?["theme"], "dark")
    }
}
