import Darwin
import Foundation
import TerminalDeckNativeCore

/// Local conflict copies contain only the original sealed operation.
/// They survive SYNC cursor advancement and never materialize a remote secret.
/// fix11 D16: an AI sign-in is never set aside (each Mac keeps and renews its own by design). Copies already kept
/// stay as they are: nothing of his is removed by this store on its own (23 Dec).
public actor BackendCloudSecretsConflicts {
    /// Sources whose value differs on each Mac by design: the other Mac's value is not a version of this Mac's.
    public static let perMacSources: Set<String> = ["provider-logins"]
    private let directory: URL
    private let requireWriter: @Sendable () throws -> Void
    public init(dataRoot: URL, requireWriter: @escaping @Sendable () throws -> Void) {
        directory = dataRoot.appendingPathComponent("cloud-secret-conflicts", isDirectory: true)
        self.requireWriter = requireWriter
    }
    public func retain(_ operation: CloudOperation) throws {
        try requireWriter()
        if Self.perMacSources.contains(operation.source.sourceId) { return }
        let envelope = try CloudWire.decode(CloudContentEnvelope.self, from: CloudSecretsCanonical.encode(operation.payload), maximumBytes: CloudWire.maximumBlobBytes)
        guard envelope.storageClass == .secrets,
              operation.payloadHash == (try CloudSecretsCrypto.hash(CloudSecretsCanonical.encode(operation.payload))) else { throw CloudFailure.invalidRequest }
        let bytes = try CloudSecretsCanonical.encode(operation)
        let file = directory.appendingPathComponent(CloudSecretsCrypto.hash(bytes) + ".json")
        if let old = try BackendAccountFiles.boundedRead(file, maximum: CloudWire.maximumBlobBytes) {
            guard old == bytes else { throw CloudFailure.checksumMismatch }
            return
        }
        try BackendAccountFiles.writeAtomic(bytes, to: file)
        guard try BackendAccountFiles.boundedRead(file, maximum: CloudWire.maximumBlobBytes) == bytes else { throw CloudFailure.checksumMismatch }
    }
    private func arrivalFile(_ reference: String) throws -> URL {
        guard reference.count == 64, reference.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else { throw CloudFailure.invalidRequest }
        return directory.appendingPathComponent("arrival-" + reference + ".sealed")
    }
    /// Immutable ciphertext only, retained and fsynced/read back before the caller receives its reference.
    public func arrivalRetain(_ ciphertext: Data) throws -> String {
        try requireWriter()
        let envelope = try JSONDecoder().decode(CloudContentEnvelope.self, from: ciphertext)
        guard envelope.storageClass == .secrets, envelope.epoch > 0, envelope.purpose.permits(.secrets),
            envelope.plainBytes >= 0, envelope.plainBytes <= Int64(CloudWire.maximumPlainChunkBytes),
            (try? CloudSecretsCrypto.decode(envelope.nonce, count: 12)) != nil,
            (try? CloudSecretsCrypto.decode(envelope.tag, count: 16)) != nil else { throw CloudFailure.invalidRequest }
        let reference = CloudSecretsCrypto.hash(ciphertext)
        let file = try arrivalFile(reference)
        try BackendArrivalW3Keys.withCurrentOwnerMutation {
            if let existing = try BackendAccountFiles.boundedRead(file, maximum: Int.max) {
                guard existing == ciphertext else { throw CloudFailure.checksumMismatch }
            } else {
                try BackendProjectSecretFilesStore.writePrivate(ciphertext, to: file, root: directory)
            }
            let handle = Darwin.open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard handle >= 0 else { throw CloudFailure.unavailable }
            defer { Darwin.close(handle) }
            guard fsync(handle) == 0, try BackendAccountFiles.boundedRead(file, maximum: Int.max) == ciphertext else { throw CloudFailure.checksumMismatch }
            try BackendCloudBrainMemoryHash.synchronizeDirectory(directory)
        }
        return reference
    }
    public func arrivalRead(_ reference: String) throws -> Data {
        guard let bytes = try BackendAccountFiles.boundedRead(arrivalFile(reference), maximum: CloudWire.maximumBlobBytes),
            CloudSecretsCrypto.hash(bytes) == reference else { throw CloudFailure.checksumMismatch }
        return bytes
    }
    private func arrivalIndexFile(_ name: String) throws -> URL {
        guard !name.isEmpty, name.utf8.count < 200, name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else { throw CloudFailure.invalidRequest }
        return directory.appendingPathComponent("arrival-index-" + name)
    }
    public func arrivalIndex(_ name: String) throws -> String? {
        guard let data = try BackendAccountFiles.boundedRead(arrivalIndexFile(name), maximum: 64) else { return nil }
        let reference = String(decoding: data, as: UTF8.self)
        _ = try arrivalFile(reference)
        return reference
    }
    public func arrivalIndex(_ name: String, reference: String) throws {
        try requireWriter()
        _ = try arrivalRead(reference)
        try BackendArrivalW3Keys.withCurrentOwnerMutation {
            try BackendProjectSecretFilesStore.writePrivate(Data(reference.utf8), to: arrivalIndexFile(name), root: directory)
            guard try arrivalIndex(name) == reference else { throw CloudFailure.checksumMismatch }
            try BackendCloudBrainMemoryHash.synchronizeDirectory(directory)
        }
    }

}
