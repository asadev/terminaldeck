using System.Runtime.CompilerServices;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class W31LfBootWiringTests
{
  private static string Source([CallerFilePath] string path = "") => path;

  [Fact]
  public void The_app_connects_the_instruction_look_to_its_cloud_log()
  {
    var windows = new DirectoryInfo(Path.GetDirectoryName(Source())!).Parent!.Parent!.Parent!;
    var path = Path.Combine(windows.FullName, "src", "TerminalDeck.App", "Integration", "AppRuntime.CloudBootFiles.cs");
    var source = File.ReadAllText(path);
    var call = source[source.IndexOf("CloudBootFilesAdapter.ForAccount(", StringComparison.Ordinal)..];
    Assert.Contains("log: WriteCloudLog", call[..call.IndexOf(';')]);
  }
}
