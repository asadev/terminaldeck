import Foundation

/// Deployment history is user data. Session addresses belong to the originating Mac;
/// names, projects, steps and results remain useful on every Mac.
public enum DeployCloudHistory {
    public static func portable(_ ledger: DeployLedger) -> DeployLedger {
        var copy = ledger
        for index in copy.runs.indices {
            copy.runs[index].by.sessionID = nil
            copy.runs[index].origin?.sessionID = nil
        }
        copy.runs.sort { $0.id < $1.id }
        copy.imports = Array(Set(copy.imports)).sorted()
        return copy
    }

    public static func encode(_ ledger: DeployLedger) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(portable(ledger))
    }

    public static func decode(_ bytes: Data) throws -> DeployLedger {
        let ledger = try JSONDecoder().decode(DeployLedger.self, from: bytes)
        guard Set(ledger.runs.map(\.id)).count == ledger.runs.count,
            ledger.runs.allSatisfy({ !$0.id.isEmpty && !$0.projectID.isEmpty && $0.startedAt.isFinite && $0.updatedAt.isFinite &&
                ($0.endedAt?.isFinite ?? true) && $0.steps.allSatisfy { ($0.startedAt?.isFinite ?? true) && ($0.endedAt?.isFinite ?? true) } }) else {
            throw CloudFailure.invalidRequest
        }
        return portable(ledger)
    }

    /// Compare individual runs, so a newer local deployment never loses to an older
    /// whole-file snapshot. Equal timestamps keep the local copy.
    public static func merging(_ incoming: DeployLedger, into local: DeployLedger) -> DeployLedger {
        var result = local
        for run in portable(incoming).runs {
            if let index = result.runs.firstIndex(where: { $0.id == run.id }) {
                if run.updatedAt > result.runs[index].updatedAt { result.runs[index] = run }
            } else { result.runs.append(run) }
        }
        result.imports = Array(Set(result.imports).union(incoming.imports)).sorted()
        result.runs.sort { $0.startedAt > $1.startedAt }
        return result
    }

    public static func contains(_ incoming: DeployLedger, in local: DeployLedger) -> Bool {
        let mine = portable(local)
        return incoming.runs.allSatisfy { run in
            mine.runs.contains { $0.id == run.id && ($0 == run || $0.updatedAt >= run.updatedAt) }
        } && Set(incoming.imports).isSubset(of: Set(mine.imports))
    }
}
