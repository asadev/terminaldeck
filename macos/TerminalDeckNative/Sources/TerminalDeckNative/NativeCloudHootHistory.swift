import Foundation
import Observation
import TerminalDeckBackend
import TerminalDeckNativeCore

extension NativeCloudChats {
    private var hootHistoryRows: [BackendCloudSessionsRead.Row] {
        all.filter { $0.isHootConversation && $0.mine != true && $0.readable == true }
    }

    /// The existing list reads also trigger a cheap end-cursor probe: the list does not carry a stream generation.
    var hootHistoryRevision: String {
        guard let account = hootHistoryAccountID else { return "off" }
        return account + ":" + String(listRevision) + ":" + hootHistoryRows.map {
            "\($0.ref):\($0.lastUsedAt ?? 0):\($0.readEventCount ?? -1)"
        }.joined(separator: ",")
    }

    func resetHootHistory() {
        hootHistoryFetch?.cancel()
        hootHistoryFetch = nil
        hootHistoryFetchKey = nil
        hootHistoryRetryAt = nil
        hootHistoryKept.use(account: nil)
        hootHistoryContentRevision += 1
    }

    func showHootHistory(in model: NativeHootChatModel, fetch: Bool = true) {
        if fetch { startHootHistoryRead() }
        let shown = hootHistoryKept.shown(hootHistoryRows.map(\.ref), account: hootHistoryAccountID)
        model.showCloudHoot(shown.events, devices: shown.devices)
    }

    /// The first phone render can use the held pages immediately; a later push carries newly read pages.
    func hootHistoryEvents(fetch: Bool) -> [HootChatEvent] {
        if fetch { startHootHistoryRead() }
        return hootHistoryKept.shown(hootHistoryRows.map(\.ref), account: hootHistoryAccountID).events
    }

    func followHootHistory(_ changed: @escaping @Sendable () async -> Bool) {
        withObservationTracking { _ = (hootHistoryRevision, hootHistoryContentRevision) } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                let seen = (self.hootHistoryRevision, self.hootHistoryContentRevision)
                guard await changed() else { return }
                self.followHootHistory(changed)
                // A second page can land while the bridge is handling the first notification.
                if seen != (self.hootHistoryRevision, self.hootHistoryContentRevision) {
                    _ = await changed()
                }
            }
        }
    }

    private func startHootHistoryRead() {
        guard let account = hootHistoryAccountID else {
            if hootHistoryFetchKey != nil { resetHootHistory() }
            return
        }
        let key = hootHistoryRevision
        guard key != hootHistoryFetchKey else { return }
        hootHistoryFetch?.cancel()
        hootHistoryFetchKey = key
        hootHistoryKept.use(account: account)
        let rows = hootHistoryRows, listRead = listRevision
        if hootHistoryKept.forget(except: Set(rows.map(\.ref))) { hootHistoryContentRevision += 1 }
        hootHistoryFetch = Task { [weak self] in
            await self?.readHootHistory(rows, listRead: listRead, account: account)
        }
    }

    private func readHootHistory(_ rows: [BackendCloudSessionsRead.Row], listRead: Int, account: String) async {
        typealias Revision = BackendHootElsewhereKeep.Revision
        let revisions = rows.map { Revision(changedAt: $0.lastUsedAt ?? 0, eventCount: $0.readEventCount, listRead: listRead) }

        // Publish each conversation's newest page before looking at its backlog.
        for (row, revision) in zip(rows, revisions) {
            var cursor = hootHistoryKept.refreshCursor(row.ref, revision: revision, account: account)
            while let request = cursor {
                let applied = await applyHootPage(row, at: request, revision: revision, account: account)
                switch applied {
                case .kept(let changed):
                    if changed { hootHistoryContentRevision += 1 }
                    cursor = hootHistoryKept.refreshCursor(row.ref, revision: revision, account: account)
                case .restart: cursor = .newest
                case .ignored: cursor = nil
                }
                if cursor != nil { try? await Task.sleep(for: .seconds(1)) }
            }
        }

        // Read back in rotation so one long history cannot delay another. Publish in batches to avoid
        // rebuilding the visible transcript for every page. Each page moves the cursor before the next request.
        var remaining = Array(zip(rows, revisions)), pending = 0
        while !remaining.isEmpty, !Task.isCancelled, hootHistoryAccountID == account {
            var next: [(BackendCloudSessionsRead.Row, Revision)] = []
            for (row, revision) in remaining {
                guard let cursor = hootHistoryKept.olderCursor(row.ref, account: account) else { continue }
                try? await Task.sleep(for: .seconds(1))
                let applied = await applyHootPage(row, at: cursor, revision: revision, account: account)
                switch applied {
                case .kept(let changed):
                    if changed { pending += 1 }
                    next.append((row, revision))
                case .restart:
                    if case .kept = await applyHootPage(row, at: .newest, revision: revision, account: account) {
                        hootHistoryContentRevision += 1
                        next.append((row, revision))
                    }
                case .ignored: break
                }
                if pending >= 8 { hootHistoryContentRevision += 1; pending = 0 }
            }
            remaining = next
        }
        if pending > 0, hootHistoryAccountID == account { hootHistoryContentRevision += 1 }
    }

    private func applyHootPage(_ row: BackendCloudSessionsRead.Row, at cursor: BackendHootElsewhereKeep.Cursor,
                               revision: BackendHootElsewhereKeep.Revision, account: String) async -> BackendHootElsewhereKeep.Applied {
        while !Task.isCancelled, hootHistoryAccountID == account {
            if let retry = hootHistoryRetryAt, retry > ContinuousClock.now {
                try? await Task.sleep(until: retry, clock: ContinuousClock())
                continue
            }
            let result = await hootHistoryPage(ref: row.ref, cursor: cursor)
            guard !Task.isCancelled, hootHistoryAccountID == account else { return .ignored }
            switch result {
            case .page(let page):
                let device = row.machineName.flatMap { $0.isEmpty ? nil : $0 } ?? "another device"
                return hootHistoryKept.apply(page, at: cursor, ref: row.ref, revision: revision, device: device, account: account)
            case .wait(let delay): hootHistoryRetryAt = ContinuousClock.now.advanced(by: delay)
            case .unavailable: return .ignored
            }
        }
        return .ignored
    }
}

extension BackendCloudSessionsRead.Row {
    var isHootConversation: Bool {
        kind == "hoot" || sessionId == "hoot" || sessionId?.hasPrefix("hoot-") == true
    }
}
