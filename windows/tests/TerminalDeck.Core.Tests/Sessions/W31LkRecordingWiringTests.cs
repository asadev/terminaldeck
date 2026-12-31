using System.Runtime.CompilerServices;

namespace TerminalDeck.Core.Tests.Sessions;

public sealed class W31LkRecordingWiringTests
{
  [Fact]
  public void The_worker_captures_unsolicited_pages_and_only_a_tall_layout_requests_the_real_size()
  {
    var source = Worker();
    Assert.Contains("liveDrawing.Read(text)", source); Assert.Contains("Live: true", source);
    Assert.Contains("TerminalDrawingStart.ErasedRows(real) == pending.Tall", source);
    Assert.Contains("if (capturedTall) { await ConsoleAsync(size, ct)", source);
    Assert.Contains("TerminalRedraw.Compose(pending.Before", source);
    Assert.Contains("if (complete) { held = null; late = null; }", source);
    Assert.DoesNotContain("if (size.Columns == inConsole", source);
  }
  private static string Worker([CallerFilePath] string file = "") => File.ReadAllText(Path.GetFullPath(Path.Combine(Path.GetDirectoryName(file)!,
    "../../../src/TerminalDeck.Platform.Windows/SessionWorkerServer.cs")));
}
