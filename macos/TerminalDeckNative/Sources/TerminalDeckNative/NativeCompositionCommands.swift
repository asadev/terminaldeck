import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore

/// commands.run over the app's one session owner: a command is a plain terminal session that the session host keeps,
/// so it goes on through an update of the app.
extension NativeCompositionProduction {
    func commandToolDefinitions(gate: BackendCompositionDeckToolsGate) throws -> [BackendDeckToolsDefinition] {
        let lifecycle = try wired(self.sessions, "sessions").lifecycle, manager = try wired(self.sessions, "sessions").manager
        let runs = BackendCommandRuns(host: .init(
            start: { input, title, exposed in
                // Never remembered: after a crash or a restart no empty terminal comes back in its place.
                try await lifecycle.create(input, context: .init(rememberTab: false, beforeExposure: exposed), holdOnFailure: false, named: title)
            },
            close: { id in try? await lifecycle.close(sessionID: id) },
            sessions: { manager.list() }, kept: { manager.keptOutput($0) },
            observe: { event in manager.remoteServeObserve { event($0.event, $0.sequence) } },
            noteStarter: { [joins] id, starter in joins.noteStarted(sessionID: id, starter: starter) }))
        commandRuns = runs
        let workspaces = files?.workspaces
        return [try BackendCommandTools.definition(runs: runs, gate: .init(gate), storageRoot: root.dataRoot.path,
            workspaceFolders: { (try? await workspaces?.liveFolders()) ?? [] })]
    }
}
