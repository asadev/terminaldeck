import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// s54 (67 % of a core): a look at the key files that are not on this Mac opened every kept record for its name.
@Suite("Cloud key files: a name is read without opening the record")
struct CloudKeyFileNamesS54LoadTests {
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func add() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }
    @Test func aThousandNamesOpenNoRecordAndAreTheSameNames() throws {
        typealias Keys = BackendCloudLooseKeyFiles
        let source = "key-files", domain = CloudSecretsDomain.mcp
        func file(_ segments: [String]) throws -> CloudSecretRecord {
            let value = Keys.File(path: try PortablePath(anchor: .home, segments: segments), sha256: String(repeating: "a", count: 64),
                                  bytes: 12, count: 1, mode: 0o600, ssh: nil)
            return try BackendCloudSecretsRecords.record(source, segments.joined(separator: "/"), domain, value)
        }
        var records = try (0..<1_000).map { try file(["work", "p\($0)", ".env.\($0)"]) }
        records.append(try file(["كتاب", "مفتاح é.pem"]))
        records.append(try BackendCloudSecretsRecords.record(source, "part", domain,
            Keys.Part(parent: String(repeating: "b", count: 64), sha256: String(repeating: "a", count: 64), bytes: 3, n: 0, count: 1, data: Data("abc".utf8))))
        records.append(try BackendCloudSecretsRecords.record("other", "x", domain, ["path": "x"]))
        let opened = Counter()
        let names = BackendCloudSecretsRecords.$opened.withValue({ opened.add() }) { records.map { Keys.name($0, source: source, domain: domain) } }
        #expect(opened.value == 0)
        let long = records.map { (try? BackendCloudSecretsRecords.decode(Keys.File.self, $0, source: source, domain: domain))?.path.segments.last ?? "Key file" }
        #expect(names == long)
        #expect(names.suffix(3) == ["مفتاح é.pem", "Key file", "Key file"])
    }
}
