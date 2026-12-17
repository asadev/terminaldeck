import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore

extension NativeCompositionProduction {
    /// A small catalogue contribution, like tag-access: one bundle on the existing core door.
    /// The integrator calls this after installDeckToolsAndOS (all live session tools exist then).
    func installAgentDoorTools() async throws {
        guard let core, let authority, let surface = coreSurface, let projects = BackendPROJRegistry.installed else {
            throw NativeRPCError(code: "composition-incomplete", message: "The agent door needs the existing core, sessions and project registry.")
        }
        let directory = root.dataRoot.appendingPathComponent("agent-door", isDirectory: true)
        let tickets = BackendAgentDoorTickets(directory: directory)
        let inbox = BackendAgentDoorInbox(directory: directory)
        let joins = self.joins, root = self.root, chats = self.sessionChats
        let read: @Sendable (BackendAgentDoorTickets.Ticket, Bool) async throws -> BackendAgentDoorTurn = { ticket, progress in
            guard let session = surface.session(id: ticket.sessionID) else { return .init(.ended) }
            if session["chat"].bool == true, let chats {
                let snapshot = try await chats.read(ticket.sessionID, cursor: nil, limit: 500)
                return BackendAgentDoorTurn.chat(snapshot, ticket: ticket, includeProgress: progress)
            }
            return try await BackendAgentDoorTurn.read(ticket: ticket, session: session, surface: surface, includeProgress: progress)
        }
        let inspect: BackendAgentDoorNotifications.Inspect = { ticket, saved, context in
            try await joins.contexts.withContext(context) { native in
                _ = try await authority.requireSession(ticket.sessionID, native: native)
                if let saved { return saved }
                return try await read(ticket, true)
            }
        }
        let dependencies = BackendAgentDoorTools.Dependencies(projects: { try await projects.projects() }, sessions: {
            let registered = (try? await projects.projects()) ?? []
            return surface.listSessions().compactMap { row in
                BackendAgentDoorTools.Session(directoryRow: row, projects: registered)
            }
        }, call: { tool, args, context, cancellation in
            // Re-enter the real gate with the SAME caller: folder grants, sender mark, action row
            // and EventsDetector all follow sessions_send exactly. No synthetic owner credential.
            let result = await core.control.call(name: tool, arguments: args, options: .init(caller: context.caller,
                attended: context.attended, granted: context.granted, cancellation: cancellation,
                sessionLimits: context.sessionLimits, relaySessionProof: context.relaySessionProof))
            guard result.ok else {
                if let refusal = result.refusal { throw BackendDeckCoreSecurityRefusal(refusal, result.error ?? "The session call was refused.") }
                throw NativeRPCError(code: result.code ?? "unavailable", message: result.error ?? "The session call did not finish.")
            }
            return result.value
        }, tickets: tickets, inbox: inbox, inspect: inspect)
        let notifications = BackendAgentDoorNotifications(tickets: tickets, sessions: { await dependencies.sessions().map(\.id) },
            inspect: inspect, observe: { ticket in try await read(ticket, false) }, publish: { key, event, turn in
            guard let current = await core.keys.get(id: key),
                  let id = event["sessionId"].string, let session = surface.session(id: id) else { return false }
            if let folders = current["folders"].elements {
                guard let cwd = session["cwd"].string,
                      folders.contains(where: { $0.string.map { BackendCompositionAuthority.within(cwd, $0) } == true }) else { return false }
            }
            guard await core.notifications.hub.enqueue(keyId: key, event: event, turn: turn) else { return false }
            _ = await core.notifications.events.offer(keyId: key, event: event)
            return true
        })
        let owner = BackendAgentDoorTools.owner, bundle = try BackendAgentDoorTools.bundle(dependencies)
        try joins.replaceContributions(owner: owner, [bundle])
        let hook = BackendAgentDoorNotificationsHook.install(notifications, markSend: { session, key, ticket in
            await core.notifications.detector.noteLeadSend(session: session, key: key, ticket: ticket)
        }, settleSend: { session, ticket, delivered in
            await core.notifications.detector.settleLeadSend(session: session, ticket: ticket, delivered: delivered)
        })
        do {
            try await root.retain(.init(name: owner, domains: [owner], ownerID: owner, invokes: [], stop: {
                BackendAgentDoorNotificationsHook.remove(hook)
                try? joins.replaceContributions(owner: owner, [])
            }))
        } catch {
            BackendAgentDoorNotificationsHook.remove(hook)
            try? joins.replaceContributions(owner: owner, [])
            throw error
        }
    }
}
