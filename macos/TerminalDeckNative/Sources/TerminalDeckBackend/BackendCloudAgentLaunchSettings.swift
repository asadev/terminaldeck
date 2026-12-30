import Foundation
import TerminalDeckNativeCore

/// Launch commands and import paths can contain private text, so their intent travels sealed.
public enum BackendCloudAgentLaunchSettings {
    public static let fields = ["account", "verifyCommand", "sourceDirectory", "sourceFile", "sourcePath", "defaultProject", "startIn", "reviewerAgent"]
    public static let paths = ["verifyCommand", "sourceDirectory", "sourceFile", "sourcePath", "defaultProject", "startIn"]
    public static func value(_ row: NativeRPCValue, home: String) -> NativeRPCValue {
        .object(fields.compactMap { field in
            guard !row[field].isNullish else { return nil }
            let value = paths.contains(field) ? row[field].string.map { NativeRPCValue.string(BackendCloudPortableIntent.export($0, home: home)) } ?? row[field] : row[field]
            return .init(field, value)
        })
    }
    public static func hash(_ row: NativeRPCValue, home: String) throws -> String {
        try CloudSyncBytes.hash(value(row, home: home).encodedJSON())
    }
    public static func store(config: BackendTaskConfiguration, stateRoot: URL, home: String,
        gate: @escaping @Sendable () async -> Bool, requireWriter: @escaping @Sendable () throws -> Void) -> BackendCloudPortableSettingsStore {
        BackendCloudPortableRecords(source: "agent-launch-settings",
            read: { try await config.cloudLaunchRecords(home: home) },
            write: { id, value, expecting, at in
                try await config.cloudLaunchWrite(id: id, value: value, expecting: expecting, at: at, home: home, requiringWriter: requireWriter)
            }).sealedStore(stateRoot: stateRoot, gate: gate, requireWriter: requireWriter)
    }
}
