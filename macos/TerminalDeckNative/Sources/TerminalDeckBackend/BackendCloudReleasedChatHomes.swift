import Foundation
import TerminalDeckNativeCore

public enum BackendCloudReleasedChatHomes {
  public static func homes(profiles: [BackendAccountProfile], home: URL, dataRoot: URL,
    environment: [String: String]) -> [BackendCloudConversationHome] {
    var result = BackendCloudConversationHomes.profileHomes(profiles)
    for provider in CloudConversationProvider.allCases {
      result.append(.init(homeID: "default-" + provider.rawValue, profileID: BackendAccountProfile.systemID(provider.rawValue),
        provider: provider, directory: home.appendingPathComponent("." + provider.rawValue)))
      let key = provider == .claude ? "CLAUDE_CONFIG_DIR" : provider == .codex ? "CODEX_HOME" : "GEMINI_CLI_HOME"
      if let path = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines), path.hasPrefix("/") {
        result.append(.init(homeID: "inherited-" + provider.rawValue, profileID: BackendAccountProfile.systemID(provider.rawValue),
          provider: provider, directory: URL(fileURLWithPath: path)))
      }
      // These names are declared by BackendScratchAgentHomes, not inferred from disk contents.
      result.append(.init(homeID: "agent-" + provider.rawValue, profileID: "agent-" + provider.rawValue,
        provider: provider, directory: dataRoot.appendingPathComponent("agent-homes/" + provider.rawValue)))
    }
    return result
  }
}
