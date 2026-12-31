using TerminalDeck.Core.Platform;

namespace TerminalDeck.Platform.Windows.Tests;

public sealed class GeminiInstallationChoiceTests : IDisposable
{
  private readonly string folder = Directory.CreateDirectory(Path.Combine(Path.GetTempPath(), "td-gemini-choice-" + Guid.NewGuid().ToString("N"))).FullName;
  [Fact]
  public void AnUpdatedGlobalGeminiReplacesTheBundledFallbackWithoutCaching()
  {
    var tools = Directory.CreateDirectory(Path.Combine(folder, "bundled")).FullName;
    var global = Directory.CreateDirectory(Path.Combine(folder, "npm")).FullName;
    var node = Path.Combine(global, "node.exe"); File.WriteAllBytes(node, []);
    var bundled = Path.Combine(tools, "gemini.exe"); File.WriteAllBytes(bundled, []);
    var roots = new[] { Path.Combine(tools, "node_modules"), Path.Combine(global, "node_modules") };
    var search = new AiInstallSearch([tools, global], roots, [global]);
    Assert.Equal(bundled, WindowsProviderLaunchPlanner.ResolveInstallation("gemini", tools, search, true).Executable);
    var entry = Path.Combine(roots[1], "@google", "gemini-cli", "dist", "index.js");
    Directory.CreateDirectory(Path.GetDirectoryName(entry)!); File.WriteAllText(entry, "synthetic upgraded package");
    var upgraded = WindowsProviderLaunchPlanner.ResolveInstallation("gemini", tools, search, true);
    Assert.Equal(node, upgraded.Executable); Assert.Equal([entry], upgraded.Prefix);
    // Deliberately supplied fixtures remain isolated from global installations.
    Assert.Equal(bundled, WindowsProviderLaunchPlanner.ResolveInstallation("gemini", tools, search, false).Executable);
  }
  public void Dispose() => Directory.Delete(folder, true);
}
