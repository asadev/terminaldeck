import Foundation
import Testing
@testable import TerminalDeckBackend

/// 9d7043bd3184: passwords and keys as people write them in commands, links and notes are hidden; ordinary words, file
/// names, ports and ids stay readable. (Every value here is made up.)
struct S25M4RedactTests {
    private static let options = BackendSharedRedactOptions(home: "/Users/testuser", username: "testuser", keepIdentity: true)

    @Test(arguments: [
        ("curl -u name:hunter2 https://x.test", "hunter2"), ("curl --user bob:s3cret! https://x.test", "s3cret"),
        ("mysql -u root -pTr0ub4dor shop", "Tr0ub4dor"), ("mysqldump -h db -psecretword shop", "secretword"),
        ("docker login -u me -p dckr99x registry.test", "dckr99x"), ("sshpass -p trueblue ssh host", "trueblue"),
        ("tool --password hunter2 --verbose", "hunter2"), ("tool --db-password trueblue -h host", "trueblue"),
        ("tool --password trueblue", "trueblue"), ("tool --token \"two words\" run", "two words"),
        ("{\"password\": 12345678, \"a\": 1}", "12345678"), ("\"password\": abc123x,", "abc123x"),
        ("postgres://app:pa/ss9w@db.test:5432/x", "ss9w"), ("Password: correct horse battery staple", "horse"),
        ("notes\nWi-Fi password: blue monkey seven\nnext line", "monkey"),
        ("key q7Xz-91bKd_" + "Tr4Wm-Zp08vLs_" + "Yh3Nc-Fg6Jt2Rb5 end", "Tr4Wm"),
    ]) func aSecretIsHidden(text: String, secret: String) {
        let once = BackendSharedRedact.redact(text, options: Self.options)
        #expect(!once.contains(secret), "\(once)")
        #expect(BackendSharedRedact.redact(once, options: Self.options) == once, "a second time changes nothing")
        let noted = DeckMemoryRedaction.redacted(text)
        #expect(!noted.contains(secret) && DeckMemoryRedaction.redacted(noted) == noted)
    }

    @Test(arguments: [
        "Use --password to sign in.", "The --token flag is required.", "Add --password-stdin or --token-file ./token.txt",
        "tool --token $GITHUB_TOKEN", "tool --password <your-password>", "--max-tokens 4096", "tool --secret config.json",
        "docker run -p 8080:80 -u 1000:1000 nginx", "mysql -p shop", "docker compose up mysql -p3306:3306", "ssh -p 2222 host",
        "curl https://x.test/a:b/c", "curl -u $USER:$TOKEN https://x.test", "http://localhost:3000/pages/@user",
        "https://host.test:8443/npm/@scope/pkg", "http://[::1]:3000/@vite/client", "git@github.com:acme/repo.git",
        "{\"max_tokens\": 4096, \"passwordLength\": 8, \"count\": 12}", "The password page has three fields.",
        "notes/sign-in-everything-comes-20261126/DECISIONS.md", "BackendFoundationTests-S6C4HostCore-Run_12-Part_3",
        "session_2026-12-22_mini-fix-nights-0-23-7-16", "agent cc55dd23-448a-46a4-b7ef-622526362486_07cb1534",
        "com-apple-CoreSimulator-SimRuntime-iOS-18-2-iPhone16Pro",
    ]) func ordinaryTextStaysReadable(text: String) {
        #expect(BackendSharedRedact.redact(text, options: Self.options) == text)
    }

    /// Which files travel to the Cloud is decided as before: a command in a note does not keep it on this Mac.
    @Test func whatTravelsIsUnchanged() {
        #expect(!BackendSharedRedact.containsKnownSecret("Run: tool --password trueblue, or mysql -psecretword shop."))
    }
}
