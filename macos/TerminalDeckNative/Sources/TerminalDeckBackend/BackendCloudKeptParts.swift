import CryptoKit
import Darwin
import Foundation
import TerminalDeckNativeCore

/// Memory at rest (31 Dec 2026). A private file is kept as pieces of 16 KB, and `BackendCloudLooseKeyFiles` seals each one in
/// a small file of its own (`loose-key-parts`). The delete rule's holding kept every piece a second time, all in one sealed
/// file: 360 and 320 MB on his Mac mini, whole in memory for as long as the app ran, and written whole when one file changed.
/// Now the holding keeps a light record (`CloudSecretKept`) and the piece is read from its own file when somebody needs it.
/// Nothing here writes or removes a file.
final class BackendCloudKeptTexts: CloudSecretTexts {
    let place: String
    private let root: URL
    private let key: SymmetricKey
    init(root: URL, key: SymmetricKey) {
        self.root = root; self.key = key
        place = root.path + "\n" + key.withUnsafeBytes { CloudSecretsCrypto.hash(Data($0)) }
    }
    /// A piece's bytes as a record holds them (base64), opened with the key it was sealed with.
    func text(_ slot: String) throws -> String {
        guard PortablePath.validSegment(slot),
              let sealed = try BackendAccountFiles.boundedRead(root.appendingPathComponent(slot), maximum: 32 * 1024) else { throw CloudFailure.unavailable }
        return try AES.GCM.open(AES.GCM.SealedBox(combined: sealed), using: key).base64EncodedString()
    }
    func has(_ slot: String) -> Bool {
        var info = stat()
        return PortablePath.validSegment(slot) && lstat(root.appendingPathComponent(slot).path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
    }
}

/// Which piece belongs to a record, and the step from a whole record to a light one.
struct BackendCloudKeptParts: Sendable {
    /// `loose-key-parts`; each account's pieces lie in one folder below it.
    let root: URL
    /// A shorter text stays in its record: the name of its piece would be as long.
    static let smallest = 1_024

    func texts(_ keys: CloudSecretsStoreKeys) -> BackendCloudKeptTexts {
        .init(root: root.appendingPathComponent(keys.shared(Data("loose-file-account".utf8)), isDirectory: true), key: keys.local)
    }
    /// As `BackendCloudLooseKeyFiles.slot` names it.
    static func slot(parent: String, sha256: String, n: Int, keys: CloudSecretsStoreKeys) -> String {
        keys.shared(Data((parent + "/" + sha256).utf8)) + "-" + String(n)
    }
    private static func name(_ record: CloudSecretRecord, keys: CloudSecretsStoreKeys) -> String? {
        let raw = record.payload.raw
        guard let parent = raw["parent"].string, let sha256 = raw["sha256"].string, let number = raw["n"].number, let n = Int(exactly: number), n >= 0 else { return nil }
        return slot(parent: parent, sha256: sha256, n: n, keys: keys)
    }
    /// The record without its bytes, only when its sealed piece was read back and holds exactly them (`readBack`: the caller
    /// has just done that). Anything else, and every record that is not a large piece, comes back as it was.
    static func light(_ record: CloudSecretRecord, keys: CloudSecretsStoreKeys, texts: any CloudSecretTexts, readBack: Bool = false) -> CloudSecretRecord {
        guard record.kept == nil, let text = record.payload.raw[CloudSecretKept.field].string, text.utf8.count >= smallest,
              let slot = name(record, keys: keys) else { return record }
        guard readBack || (try? texts.text(slot)) == text else { return record }
        return record.light(slot: slot, texts: texts)
    }
    /// A holding of this form that 0.23.8 wrote again: that version knows nothing of the piece's name and leaves it out.
    static func withoutText(_ record: CloudSecretRecord) -> Bool {
        let raw = record.payload.raw
        return record.kept == nil && raw["parent"].string != nil && raw["n"].number != nil && raw["data"].string == nil
    }
    /// Such a record, light again; nil when its piece is not there.
    static func found(_ record: CloudSecretRecord, keys: CloudSecretsStoreKeys, texts: any CloudSecretTexts) -> CloudSecretRecord? {
        guard let slot = name(record, keys: keys), let text = try? texts.text(slot) else { return nil }
        let raw = record.payload.raw.setting(CloudSecretKept.field, .string(text))
        return CloudSecretRecord(sourceId: record.sourceId, recordId: record.recordId, domain: record.domain, payload: .init(raw)).light(slot: slot, texts: texts)
    }
}
