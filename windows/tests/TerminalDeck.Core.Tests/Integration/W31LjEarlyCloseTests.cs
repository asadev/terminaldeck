using System.Runtime.CompilerServices;

namespace TerminalDeck.Core.Tests.Integration;

public sealed class W31LjEarlyCloseTests
{
  [Fact]
  public void Phone_cleanup_checks_for_a_connected_Hoot_before_unsubscribing()
  {
    var source = File.ReadAllText(Path.Combine(Windows(), "src", "TerminalDeck.App", "Integration", "PhoneExtendedWorkspace.cs"));
    var cleanup = source[source.IndexOf("private void DisposePhoneExtendedWorkspace()", StringComparison.Ordinal)..];
    Assert.Contains("if (Hoot is { } hoot) hoot.Changed -= PhonePushHootChanged;", cleanup);
    Assert.DoesNotContain("Hoot.Changed -=", cleanup);
    Assert.Contains("phoneArtifactServer?.Dispose()", cleanup);
  }

  private static string Windows([CallerFilePath] string file = "") => new DirectoryInfo(Path.GetDirectoryName(file)!).Parent!.Parent!.Parent!.FullName;
}
