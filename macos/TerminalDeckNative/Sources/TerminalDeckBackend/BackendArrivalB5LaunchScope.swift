import Foundation
import TerminalDeckNativeCore

/// The zero-argument engine barrier reads the value of THIS launch task. A
/// concurrent restore cannot replace it, and an unscoped call is unavailable.
public enum BackendArrivalB5LaunchScope {
  @TaskLocal public static var requirements: BackendArrivalW4AI.SessionRequirements? = nil

  public static func current() throws -> BackendArrivalW4AI.SessionRequirements {
    guard let requirements else { throw BackendArrivalW4AI.Failure.ownerBindingUnavailable }
    return requirements
  }

  /// `input` is pinned by the existing profile resolver; helpers come from the
  /// actual registered project owner, including a positively known empty set.
  /// Neither missing profile nor missing helper coverage is filled with a guess.
  public static func resolved(_ input: BackendCreateSessionInput, provider: BackendProviderSpec,
    context: BackendLaunchContext, projectPrograms: Set<String>) throws -> BackendArrivalW4AI.SessionRequirements {
    guard input.provider == provider.id, input.shellAgent == nil,
      !input.cwd.isEmpty, input.cwd.hasPrefix("/"), !input.cwd.contains("\0"),
      !projectPrograms.contains(where: { $0.isEmpty || $0.contains(where: { $0.isNewline || $0 == "\0" }) }) else {
      throw BackendArrivalW4AI.Failure.ownerBindingUnavailable
    }
    if provider.id == "shell" {
      return .init(programs: projectPrograms, providers: [], settingsProviders: [], projectId: input.projectId)
    }
    var programs = projectPrograms
    programs.insert(provider.id)
    guard BackendCreateSessionInput.chatProviders.contains(provider.id) else {
      // A custom provider has an executable requirement but no inferred
      // subscription sign-in or standard provider settings home.
      return .init(programs: programs, providers: [], settingsProviders: [], projectId: input.projectId)
    }
    guard let profile = input.profileId, !profile.isEmpty,
      !profile.contains(where: { $0.isNewline || $0 == "\0" }) else { throw BackendArrivalW4AI.Failure.ownerBindingUnavailable }
    let login = BackendArrivalProgramSignIns.Requirement(provider: provider.id, profileId: profile)
    var settings = [login]
    if let home = input.homeProfileId, home != profile {
      guard !home.isEmpty, !home.contains(where: { $0.isNewline || $0 == "\0" }),
        provider.id == "claude", context.deviceBoundary == nil, context.appFenceID == nil, !context.isAppComposed else {
        throw BackendArrivalW4AI.Failure.ownerBindingUnavailable
      }
      settings.append(.init(provider: provider.id, profileId: home))
    }
    return .init(programs: programs, providers: [login], settingsProviders: settings, projectId: input.projectId)
  }
}
