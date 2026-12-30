import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore

@MainActor
enum NativeCloudAIAppSettings {
    nonisolated static func stores(source: NativeCloudAISettings.Source, dataRoot: URL, home: URL,
        requireWriter: @escaping @Sendable () throws -> Void) -> [any CloudSecretsLogicalStore] {
        let root = NativeProjectSecretFiles.stateRoot(dataRoot)
        let keys: @Sendable () async throws -> BackendDeckCoreSecurityAccessKeys = {
            guard let owner = await MainActor.run(body: { source.production?.core?.keys }) else { throw CloudFailure.unavailable }
            return owner
        }
        let settings = BackendCloudPortableSettingsStore(sourceId: "ai-app-settings", inventoryRow: "I21", stateRoot: root.appendingPathComponent("ai-app-settings"),
            read: { try await keys().cloudSettingsBytes(home: home.path) },
            apply: { bytes in try requireWriter(); return try await keys().cloudSettingsApply(bytes, home: home.path, requiringWriter: requireWriter) },
            verify: { try await keys().cloudSettingsVerify($0, home: home.path) },
            gate: { await NativeCloudFileKindsGate.appSourcesOpen() }, requireWriter: requireWriter)
        let tabs = BackendCloudPortableSettingsStore(sourceId: "browser-tabs", inventoryRow: "I22", stateRoot: root.appendingPathComponent("browser-tabs"),
            read: {
                let bytes = try await MainActor.run { try NativeBrowserTabs.shared.cloudTabsBytes() }
                let document = try CloudBrowserTabsDocument.decode(bytes)
                return document.at == 0 && document.list.tabs.isEmpty ? Data("{}".utf8) : bytes
            },
            apply: { bytes in try await MainActor.run { try NativeBrowserTabs.shared.cloudTabsApply(bytes, requiringWriter: requireWriter) } },
            verify: { bytes in
                try await MainActor.run { try NativeBrowserTabs.shared.cloudTabsVerify(bytes) }
            }, gate: { await NativeCloudFileKindsGate.appSourcesOpen() }, requireWriter: requireWriter)
        return [settings, tabs]
    }
}
