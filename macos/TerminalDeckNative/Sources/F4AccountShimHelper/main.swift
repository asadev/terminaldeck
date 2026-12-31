import Foundation
import TerminalDeckBackend

// Test-only helper. No path ever falls through to the person's real security command.
if CommandLine.arguments.dropFirst().first == "vault:capabilities" {
    print(BackendAccountSecurityShimClient.capabilities)
    exit(0)
}
if CommandLine.arguments.dropFirst().first == "vault:security" {
    let environment = ProcessInfo.processInfo.environment
    guard let fake = environment["F4_FAKE_SECURITY"], fake.hasPrefix("/"), fake != "/usr/bin/security",
          FileManager.default.isExecutableFile(atPath: fake) else { exit(1) }
    exit(BackendAccountSecurityShimClient.main(arguments: Array(CommandLine.arguments.dropFirst(2)),
        environment: environment, realSecurity: fake))
}
exit(64)
