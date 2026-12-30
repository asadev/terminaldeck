import Foundation
import TerminalDeckNativeCore

/// Choices name the retained account identity. Project folders below the user's
/// home use a home-relative spelling, never the other Mac's account name.
public struct BackendCloudAccountRouting: Codable, Equatable, Sendable {
    public let app: Bool
    public let projects: [String]
    public let seats: [String]
    /// fix9 join C23: when each level's choice for this AI was last made on the sending Mac (ms), by level: "app",
    /// "~/<folder>" or "seat:<key>". A level listed here but not above was set to another account or cleared then.
    /// nil (older senders): the older rule, a choice already made here is kept.
    public let edited: [String: Int64]?
    public init(app: Bool = false, projects: [String] = [], seats: [String] = [], edited: [String: Int64]? = nil) {
        self.app = app; self.projects = projects; self.seats = seats; self.edited = edited
    }
    public var isEmpty: Bool { !app && projects.isEmpty && seats.isEmpty }
    /// Nothing to say at all: no choice of this account and no edit time (a cleared choice still travels).
    public var carriesNothing: Bool { isEmpty && (edited ?? [:]).isEmpty }
    static func project(_ path: String) -> Bool { path.hasPrefix("~/") && CloudBootFilesRules.cleanRelative(String(path.dropFirst(2))) }
    public func validate() throws {
        func project(_ path: String) -> Bool { Self.project(path) }
        guard projects.allSatisfy(project), seats.allSatisfy(BackendAccountLevel.validSeatKey),
            (edited ?? [:]).allSatisfy({ key, at in
                at >= 0 && (key == "app" || project(key) || key.hasPrefix("seat:") && BackendAccountLevel.validSeatKey(String(key.dropFirst(5))))
            }) else { throw CloudFailure.invalidRequest }
    }
    /// The portable level names this record chooses this account at.
    var chosenKeys: Set<String> { Set((app ? ["app"] : []) + projects + seats.map { "seat:" + $0 }) }
}

extension BackendAccountProfileStore {
    private func portableLevel(_ key: String) -> BackendAccountLevel? {
        if key == "app" { return .app }
        if key.hasPrefix("seat:") { return .seat(key: String(key.dropFirst(5))) }
        if key.hasPrefix("~/") { return .project(path: configuration.homeDirectory.appendingPathComponent(String(key.dropFirst(2))).standardizedFileURL.path) }
        return nil
    }
    public func cloudRouting(_ profile: BackendAccountProfile) throws -> BackendCloudAccountRouting {
        let current = try snapshot().levels
        let home = configuration.homeDirectory.standardizedFileURL.path
        // Names go in the composed form. A level the receiving Mac's check would refuse is left out alone, so it never
        // takes the account's sign-in and its other choices with it.
        func portable(_ path: String) -> String? {
            guard path.hasPrefix(home + "/") else { return nil }
            let key = ("~" + String(path.dropFirst(home.count))).precomposedStringWithCanonicalMapping
            return BackendCloudAccountRouting.project(key) ? key : nil
        }
        var edited: [String: Int64] = [:]
        let suffix = "|" + profile.provider
        for (key, at) in choiceEdits(provider: profile.provider) {
            let level = String(key.dropLast(suffix.count))
            guard at >= 0 else { continue }
            if level == "app" { edited["app"] = at }
            else if level.hasPrefix("seat|") {
                let seat = String(level.dropFirst(5))
                if BackendAccountLevel.validSeatKey(seat) { edited["seat:" + seat] = at }
            } else if level.hasPrefix("project|"), let key = portable(String(level.dropFirst(8))) { edited[key] = at }
        }
        return BackendCloudAccountRouting(app: current.app[profile.provider] == profile.id,
            projects: current.projects.compactMap { path, choices in
                choices[profile.provider] == profile.id ? portable(path) : nil
            }.sorted(), seats: current.seats.compactMap { key, choices in
                choices[profile.provider] == profile.id && BackendAccountLevel.validSeatKey(key) ? key : nil
            }.sorted(), edited: edited.isEmpty ? nil : edited)
    }
    /// With edit times (fix9 join C23): the newer choice wins at each level, and a newer choice of another account (or a
    /// clear) there takes this account off. Without them (older senders): a populated local choice wins; joining never
    /// overwrites a choice already made here.
    public func cloudImportRouting(_ routing: BackendCloudAccountRouting, profile: BackendAccountProfile) throws -> CloudApplyStatus {
        try routing.validate()
        var changed = false, conflict = false
        let chosen = routing.chosenKeys
        for key in chosen.union((routing.edited ?? [:]).keys).sorted() {
            guard let level = portableLevel(key) else { continue }
            if case .seat(let seat) = level, !BackendAccountLevel.validSeatKey(seat) { continue }
            let existing = assigned(level, provider: profile.provider)
            guard let incoming = routing.edited?[key] else {
                // The older rule.
                if let existing { if existing != profile.id { conflict = true }; continue }
                try setLevel(level, provider: profile.provider, id: profile.id)
                changed = true
                continue
            }
            let local = choiceEditedAt(level, provider: profile.provider) ?? 0
            if chosen.contains(key) {
                guard existing != profile.id, incoming >= local else { continue }
                try setLevel(level, provider: profile.provider, id: profile.id, editedAt: incoming)
                changed = true
            } else if existing == profile.id, incoming > local {
                try setLevel(level, provider: profile.provider, id: nil, editedAt: incoming)
                changed = true
            }
        }
        return changed ? .applied : conflict ? .keptBoth : .alreadyPresent
    }
    /// Read-back: every level the record chooses this account at holds it, unless a newer choice made here wins.
    public func cloudRoutingSettled(_ routing: BackendCloudAccountRouting, profile: BackendAccountProfile) throws -> Bool {
        let actual = try cloudRouting(profile).chosenKeys
        for key in routing.chosenKeys where !actual.contains(key) {
            guard let incoming = routing.edited?[key], let level = portableLevel(key),
                (choiceEditedAt(level, provider: profile.provider) ?? 0) > incoming else { return false }
        }
        return true
    }
}
