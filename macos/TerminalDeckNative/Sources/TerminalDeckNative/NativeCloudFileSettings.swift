import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore

@MainActor
enum NativeCloudFileSettings {
    static func factory(production: NativeCompositionProduction, requireWriter: @escaping @Sendable () throws -> Void)
        -> @Sendable (String, String) -> [any CloudSecretsLogicalStore] {
        let source = NativeCloudAISettings.Source(production), dataRoot = production.root.dataRoot
        let home = production.configuration.homeDirectory
        let customAgents = production.clients?.customAgents
        let dashboards = production.files?.dashboards
        let reports = production.routinesOwner?.reports
        let roster = NativeCloudRecordsOwners.roster
        return { subject, _ in
            let foldersFile = NativeCloudBootPlaces.choicesFile(dataRoot: dataRoot, subjectHash: subject)
            // fix9 join C66: while the app's folders are not ready here, only these kinds wait (never the hand-over).
            let places: @Sendable () async throws -> [BackendCloudBootFilesPlace] = {
                guard await MainActor.run(body: { source.production != nil }) else { throw BackendCloudOwnerNotReady() }
                do { _ = try await NativeCloudBootPlaces.checkedProfileList() } catch CloudFailure.unavailable { throw BackendCloudOwnerNotReady() }
                return await NativeCloudBootPlaces.current(file: foldersFile).places
            }
            let inventory = BackendCloudInstructionSecrets.Inventory()
            let instructionFiles = BackendCloudLooseKeyFiles(stateRoot: NativeProjectSecretFiles.stateRoot(dataRoot).appendingPathComponent("instruction-assets"),
                paths: {
                    var anchors = try [BackendArrivalPaths.Anchor(identity: PortablePath(anchor: .home), localPath: home.path),
                        BackendArrivalPaths.Anchor(identity: PortablePath(anchor: .deck), localPath: dataRoot.path)]
                    for place in try await places() {
                        let identity = try PortablePath(anchor: .project,
                            projectId: place.kind == .project ? place.projectID ?? place.identity : "ai-" + place.kind.rawValue,
                            rootId: place.kind == .project ? place.rootID ?? "primary" : BackendCloudInstructionSecrets.token(place.identity))
                        if !anchors.contains(where: { $0.identity == identity }) {
                            anchors.append(try .init(identity: identity, localPath: place.root.path))
                        }
                    }
                    return try BackendArrivalPaths(anchors: anchors)
                }, roots: { [] }, sourceId: "instruction-secrets", inventoryRow: "I09", domain: .app,
                deckFiles: ["hoot/CLAUDE.md"], preparePath: { path in
                    guard path.anchor == .project, let project = path.projectId, let root = path.rootId else { return }
                    if project.hasPrefix("ai-"), let kind = CloudBootFilesPlaceKind(rawValue: String(project.dropFirst(3))),
                        let identity = BackendCloudInstructionSecrets.identity(root) {
                        _ = try await NativeCloudBootPlaces.resolveHome(kind, identity: identity, file: foldersFile)
                    } else {
                        _ = try await NativeCloudBootPlaces.resolveProject(project, root: root, file: foldersFile)
                    }
                }, explicitFiles: {
                    try await inventory.files(places: places(), hootRoot: dataRoot.appendingPathComponent("hoot"), home: home)
                }, captureGate: { await NativeCloudFileKindsGate.appSourcesOpen() },
                placeable: { BackendCloudInstructionSecrets.sealedScope($0) }, requireWriter: requireWriter)
            let settings = BackendCloudAGSSettingsStore(stateRoot: NativeProjectSecretFiles.stateRoot(dataRoot).appendingPathComponent("agent-settings"), owner: {
                guard let owner = await MainActor.run(body: { source.production?.agentSettings?.store }) else { throw CloudFailure.unavailable }
                return owner
            }, gate: { await NativeCloudFileKindsGate.appSourcesOpen() }, requireWriter: requireWriter)
            let history = BackendCloudDeployHistoryStore(stateRoot: NativeProjectSecretFiles.stateRoot(dataRoot).appendingPathComponent("deployment-history"),
                read: { try await DeployBoard.shared.cloudHistoryBytes() },
                apply: { try await DeployBoard.shared.cloudHistoryApply($0, requiringWriter: requireWriter) },
                gate: { await NativeCloudFileKindsGate.appSourcesOpen() }, requireWriter: requireWriter)
            let projects: @Sendable () async throws -> [BackendCloudBrainProjectRoot] = {
                try await places().filter { $0.kind == .project && $0.chosen }.map {
                    .init(projectId: $0.projectID ?? $0.identity, rootId: $0.rootID ?? "primary", path: $0.root)
                }
            }
            var portable: [any CloudSecretsLogicalStore] = []
            let privateRoot = NativeProjectSecretFiles.stateRoot(dataRoot).appendingPathComponent(subject)
            if let roster {
                portable.append(BackendCloudAgentLaunchSettings.store(config: roster, stateRoot: privateRoot.appendingPathComponent("agent-launch-settings"), home: home.path,
                    gate: { await NativeCloudFileKindsGate.appSourcesOpen() }, requireWriter: requireWriter))
            }
            if let customAgents {
                portable.append(BackendCloudPortableRecords.customAgents(customAgents, requiringWriter: requireWriter).sealedStore(
                    stateRoot: privateRoot.appendingPathComponent("custom-cli-agents"), gate: { await NativeCloudFileKindsGate.appSourcesOpen() }, requireWriter: requireWriter))
            }
            if let dashboards {
                portable.append(BackendCloudPortableRecords.dashboards(dashboards, projects: projects, requiringWriter: requireWriter).sealedStore(
                    stateRoot: privateRoot.appendingPathComponent("dashboard-layouts"), inventoryRow: "I11", gate: { await NativeCloudFileKindsGate.appSourcesOpen() }, requireWriter: requireWriter))
            }
            if let reports {
                portable.append(BackendCloudPortableRecords.routineReports(reports, projects: projects, requiringWriter: requireWriter).sealedStore(
                    stateRoot: privateRoot.appendingPathComponent("routine-report-history"), inventoryRow: "I28", gate: { await NativeCloudFileKindsGate.appSourcesOpen() }, requireWriter: requireWriter))
            }
            // fix9 C28: the same witness as key files, so a private file an AI deleted is deleted everywhere (Bin 30 days),
            // and one removed by hand stays "Not on this Mac" only.
            let instructionVanished = BackendCloudKeysVanished(who: { id, seen, gone in
                guard let path = try? await instructionFiles.localPath(recordID: id) else { return .cannotKnow }
                return await CloudDeleteWitnessSlot.shared.who(removed: URL(fileURLWithPath: path),
                    lastSeen: Date(timeIntervalSince1970: Double(seen) / 1000),
                    seenGoneAt: Date(timeIntervalSince1970: Double(gone) / 1000))
            }, device: { await NativeProjectSecretFiles.deleteIdentity()?.mac },
                deviceName: { NativeProjectSecretFiles.deviceName() }, judgesAbsence: false)
            let instructionOwner = instructionFiles.deleteRuleStore(stateRoot: NativeProjectSecretFiles.stateRoot(dataRoot),
                gate: { await NativeProjectSecretFiles.deleteRuleGate() },
                serviceClock: { await NativeProjectSecretFiles.deleteIdentity()?.at }, vanished: instructionVanished)
            return [instructionOwner, settings, history] + portable + NativeCloudAIAppSettings.stores(source: source, dataRoot: dataRoot, home: home, requireWriter: requireWriter)
        }
    }
}
