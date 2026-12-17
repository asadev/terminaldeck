import Foundation
import TerminalDeckNativeCore

/// The profile owner's root declarations, reused by released I09. Paths stay local.
public enum BackendCloudBootHomes {
  public static func places(configuration: BackendAccountConfiguration, profiles: [BackendAccountProfile],
    remembered: [String: [String]] = [:]) -> [BackendCloudBootFilesPlace] {
    var homes = profiles.filter { CloudBootFilesPlaceKind(rawValue: $0.provider) != nil }.map {
      BackendCloudBrainProviderHome(provider: $0.provider, profileId: $0.id, home: URL(fileURLWithPath: $0.configDir))
    }
    for provider in ["claude", "codex", "gemini"] {
      let redirected = URL(fileURLWithPath: configuration.systemDirectory(provider), isDirectory: true)
      if !homes.contains(where: { $0.provider == provider && $0.profileId == BackendAccountProfile.systemID(provider) }) {
        homes.append(.init(provider: provider, profileId: BackendAccountProfile.systemID(provider), home: redirected))
      }
      let conventional = configuration.homeDirectory.appendingPathComponent("." + provider)
      // Compared as paths: a URL with or without its final slash is the same folder (a home not made yet has none).
      if !homes.contains(where: { $0.provider == provider && $0.home.standardizedFileURL.path == conventional.standardizedFileURL.path }) {
        homes.append(.init(provider: provider, profileId: "default", home: conventional))
      }
    }
    homes.append(.init(provider: "agents", profileId: "shared", home: configuration.homeDirectory.appendingPathComponent(".agents")))
    for (provider, identities) in remembered {
      for identity in identities where !homes.contains(where: { $0.provider == provider && $0.profileId == identity }) {
        if let root = destination(kind: provider, identity: identity, configuration: configuration, profiles: profiles) {
          homes.append(.init(provider: provider, profileId: identity, home: root))
        }
      }
    }
    var seen = Set<String>()
    return homes.compactMap { home in
      guard let kind = CloudBootFilesPlaceKind(rawValue: home.provider), kind != .project,
        seen.insert(home.provider + "\n" + home.profileId).inserted else { return nil }
      return .init(kind: kind, identity: home.profileId, root: home.home,
        optional: home.profileId == BackendAccountProfile.systemID(home.provider) || home.profileId == "default" || home.provider == "agents" && home.profileId == "shared")
    }
  }

  public static func destination(kind: String, identity: String, configuration: BackendAccountConfiguration,
    profiles: [BackendAccountProfile]) -> URL? {
    guard let provider = CloudBootFilesPlaceKind(rawValue: kind), provider != .project else { return nil }
    if profiles.contains(where: { $0.id == identity && $0.provider != kind }) { return nil }
    if let existing = profiles.first(where: { $0.provider == kind && $0.id == identity }) {
      return URL(fileURLWithPath: existing.configDir, isDirectory: true)
    }
    if identity == BackendAccountProfile.systemID(kind) { return URL(fileURLWithPath: configuration.systemDirectory(kind), isDirectory: true) }
    if identity == "default" || kind == "agents" && identity == "shared" {
      return configuration.homeDirectory.appendingPathComponent("." + kind, isDirectory: true)
    }
    // Same retained profile naming rule, never an absolute path supplied by another Mac.
    guard identity.range(of: "^[a-z0-9][a-z0-9-]{0,63}$", options: .regularExpression) != nil else { return nil }
    return configuration.profilesRoot.appendingPathComponent(identity, isDirectory: true)
  }
}
