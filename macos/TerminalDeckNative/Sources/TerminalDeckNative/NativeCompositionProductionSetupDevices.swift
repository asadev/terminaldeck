import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore

extension NativeCompositionProduction {
    /// TS setup:status / prereq:check over the one native detection the diagnostics also use
    /// (agent CLIs, prerequisites, GitHub Copilot, hook endpoint); it serves setup.status too.
    func installSetup(detection: BackendMacAppSetupNativeDetection) async throws -> @Sendable (NativeRPCContext) async throws -> NativeRPCValue {
        let owner = "native-composition:setup", authority = try wired(self.authority, "authority")
        try await BackendMacAppSetupSnapshot.register(root.registry, detection: detection, ownerID: owner, authorize: { context in
            if context.caller == .nativeApp { try authority.requireLocalUI(context) } else { try authority.authorizeMetadata(context) }
        })
        try await root.retain(.init(name: "setup", domains: ["setup"], ownerID: owner, invokes: ["prereq:check", "setup:status"],
            stop: { [registry = root.registry] in await registry.removeOwner(owner) }))
        return { context in
            #if TD_HOST_ACCOUNT_BRIDGE
            return try await BackendHOSTProfileScope.withContext(context) {
                try await BackendMacAppSetupSnapshot.read(detection)
            }
            #else
            return try await BackendMacAppSetupSnapshot.read(detection)
            #endif
        }
    }

    /// TS devices/ipc.ts: one device manager for the Devices page and the devices.* tools.
    func installDevices() async throws -> BackendCompositionDevices.Installed {
        if let devices { return devices }
        let authority = try wired(self.authority, "authority"), sessions = try wired(self.sessions, "sessions")
        let installed = try await BackendCompositionDevices.install(registry: root.registry, authority: authority,
            providers: root.providers, environment: configuration.inheritedEnvironment, home: configuration.homeDirectory.path,
            helper: configuration.helperExecutable.path, dataFolder: configuration.dataDirectory)
        do {
            try await root.retain(.init(name: "devices", domains: ["devices"], ownerID: installed.ownerID,
                invokes: installed.invokes, events: installed.events, stop: { await installed.stop() }))
        } catch { await installed.stop(); throw error }
        devices = installed
        sessionSimulator = try await NativeCompositionINT2SessionSimulator.install(root: root, authority: authority,
            sessions: sessions, devices: installed, sendToHoot: { [weak self] text, blocks, context, validate in
                guard let runtime = await MainActor.run(body: { self?.hoot?.runtime }) else {
                    throw NativeRPCError(code: "unavailable", message: "Hoot is not ready. Keep this picture and send it again.")
                }
                return try await runtime.sayValidated(text, attachments: blocks, context: context, validateSource: validate)
            })
        return installed
    }

    /// TS remote/ipc.ts: the Remote settings page's own channels over the one host service.
    func installRemoteSettings(endpoint: BackendRemoteHost) async throws {
        guard let remoteHost else { throw NativeRPCError(code: "composition-incomplete", message: "Remote settings need the host service.") }
        let owner = "native-composition:remote-settings", authority = try wired(self.authority, "authority")
        guard let registration = remoteRegistration else { throw NativeRPCError(code: "composition-incomplete", message: "Remote serving is not registered.") }
        let channels = try await BackendCompositionRemoteChannels.register(registry: root.registry, ownerID: owner, authority: authority,
            service: remoteHost, settings: state, dropConnection: { await endpoint.dropConnection($0) },
            rosterChanged: { await registration.rosterChanged() })
        // TS server.ts remote:device:revoke: the roster's one cascade, then the device list.
        guard let trust = remoteTrust else { throw NativeRPCError(code: "composition-incomplete", message: "Remote trust is not open.") }
        try await root.registry.register("remote:device:revoke", ownerID: owner, policy: { try authority.authorizeMutation($0) }) { context, args in
            if let id = context.argument(0, in: args).string, !id.isEmpty { _ = try await registration.revoke(id) }
            return .array(await trust.listDevices().map(\.value))
        }
        // server.ts settingsServe + the settings.changed push: the two machine-owned
        // settings for this machine's own phones, installed before any peer connects.
        let serverSettings = BackendCompositionRemoteSettings(state: state)
        let feature = try await endpoint.installFeatures(ownerID: owner, features: [serverSettings.feature()], connectionClosed: { _ in })
        let pushes = state.observePreferenceWrites { [report] patch in
            // Which preferences changed, when (walk-1 theme flip): keys, and the theme's new value.
            let keys = patch.fields?.map(\.key).sorted().joined(separator: ",") ?? "?"
            report("prefs written: " + keys + (patch["theme"].string.map { " theme=" + $0 } ?? ""))
            Task { try? await endpoint.remoteServePushToOwnDevices(message: try await serverSettings.changed(), claiming: BackendCompositionRemoteSettings.capability) }
        }
        // Owner's rule (14 Nov): a device paired the old way that has not connected for 30 days is removed by itself,
        // through the same removal as its Remove button, one line in the log (BackendRemoteStaleDevices: running days
        // only). Never at launch: first half an hour after it, then every six hours. Account devices are not on this roster.
        let staleSweep = Task.detached(priority: .utility) { [report] in
            var wait = BackendRemoteStaleDevices.firstCheck
            while !Task.isCancelled {
                try? await Task.sleep(for: wait)
                wait = BackendRemoteStaleDevices.interval
                guard !Task.isCancelled else { return }
                await BackendRemoteStaleDevices.sweep(directory: trust.directory,
                    devices: { await trust.listDevices() },
                    connected: { await endpoint.remoteServeConnectedDeviceIDs() },
                    noteSeen: { ids, now in try await trust.noteSeen(ids, at: now) },
                    revoke: { id, quietBefore in try await registration.revoke(id, quietBefore: quietBefore) }, report: report)
            }
        }
        try await root.retain(.init(name: "remote-settings", domains: ["remote-settings"], ownerID: owner, invokes: Set(channels + ["remote:device:revoke"]),
            stop: { [registry = root.registry] in staleSweep.cancel(); await pushes.cancelAndWait(); await feature.cancelAndWait(); await registry.removeOwner(owner) }))
    }
}
