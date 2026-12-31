using System.Diagnostics;
using System.Text;
using TerminalDeck.Core.Platform;
using TerminalDeck.Core.Sessions;
using TerminalDeck.Core.Storage;
using static TerminalDeck.Core.Tests.Sessions.Clo31MadeUpProgram;

namespace TerminalDeck.Platform.Windows.Tests;

// The session's own worker with a made-up program behind a real console: its conversation changes between its two drawings of a new
// size, so it is asked for both once more (31 December).
public sealed class WorkerAsksOnceMoreTests
{
  // drawings: how many of its four it makes. Instead of the third one it goes on printing, when it makes two.
  [Theory(Timeout = 60000)] [InlineData(4)] [InlineData(3)] [InlineData(2)]
  public async Task EveryMessageStandsOnceHoweverTheProgramAnswers(int drawings)
  {
    using var ct = new CancellationTokenSource(TimeSpan.FromSeconds(50));
    var root = AppDataRoot.Explicit(Path.Combine(Path.GetTempPath(), "td-asks-once-more", Guid.NewGuid().ToString("N"))); WindowsPrivateDirectory.Ensure(root.DirectoryPath);
    string File_(string name) => Path.Combine(root.DirectoryPath, name);
    Said[] mid = Many(0, 12, n => Step($"mid-{n}")), later = [.. mid, .. Many(0, 3, n => Step($"new-{n}"))], then = Many(0, 2, n => Told($"then-{n}"));
    string[] texts = [Screen(mid, 160).Text, Drawing(mid, 160, 1000), Drawing(later, 160, 9), drawings > 2 ? Drawing(later, 160, 1000) : More(then, 160), drawings > 3 ? Drawing(later, 160, 9) : ""];
    for (var at = 0; at < texts.Length; at++) File.WriteAllText(File_(at + ".txt"), texts[at]);
    File.WriteAllText(File_("program.ps1"), """
      param([string]$Root)
      [Console]::OutputEncoding = New-Object Text.UTF8Encoding $false
      $mode = Add-Type -PassThru -Name Mode -Namespace TdTest -MemberDefinition '[DllImport("kernel32.dll")] public static extern IntPtr GetStdHandle(int n); [DllImport("kernel32.dll")] public static extern bool SetConsoleMode(IntPtr h, uint m);'
      [void]$mode::SetConsoleMode($mode::GetStdHandle(-11), 7)
      $out = [Console]::OpenStandardOutput(); $n = 0; $last = '160x40'
      function Put { $f = Join-Path $Root "$n.txt"; if (Test-Path $f) { $b = [IO.File]::ReadAllBytes($f); $out.Write($b, 0, $b.Length); $out.Flush() } }
      Put; Set-Content (Join-Path $Root 'ready') '1'
      while ($true) {
        $now = "$([Console]::WindowWidth)x$([Console]::WindowHeight)"
        if ($now -ne $last) { $last = $now; $n++; Put; Add-Content (Join-Path $Root 'sizes') $now }
        Start-Sleep -Milliseconds 5
      }
      """);
    var environment = Environment.GetEnvironmentVariables().Cast<System.Collections.DictionaryEntry>().Where(e => !((string)e.Key).StartsWith('=')).ToDictionary(e => (string)e.Key, e => (string)e.Value!, StringComparer.OrdinalIgnoreCase);
    var program = new ProcessLaunch(Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe"), ["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", File_("program.ps1"), root.DirectoryPath], environment, root.DirectoryPath);
    var row = new SessionRecord(new(Guid.NewGuid().ToString(), "claude", root.DirectoryPath, "Made-up program"), Guid.NewGuid().ToString("N"), SessionState.Starting);
    const string secret = "asks-once-more"; var worker = new SessionWorkerServer(root, new(row, program, new(160, 40)), Encoding.UTF8.GetBytes(secret));
    var running = worker.RunAsync(ct.Token);
    async Task<WorkerMessage> Send(string operation, TerminalSize? size = null)
    {
      await using var pipe = await WorkerPaths.ConnectAsync(root, row.CreationKey, ct.Token);
      await KeeperWire.WriteAsync(pipe, new WorkerRequest { Secret = secret, CreationKey = row.CreationKey, Operation = operation, Size = size }, cancellationToken: ct.Token);
      return await KeeperWire.ReadAsync<WorkerMessage>(pipe, true, ct.Token);
    }
    try
    {
      while (!File.Exists(File_("ready"))) { Assert.False(running.IsCompleted); await Task.Delay(50, ct.Token); }
      while (!(await Send("snapshot")).Snapshot!.Replay.Contains("mid-11)")) await Task.Delay(50, ct.Token);
      await Task.Delay(200, ct.Token); var size = new TerminalSize(160, 9); var timer = Stopwatch.StartNew();
      await Send("resize", size); WorkerSnapshot shown;
      do { await Task.Delay(20, ct.Token); shown = (await Send("snapshot")).Snapshot!; } while (shown.ReplaySize != size);
      Assert.True(timer.ElapsedMilliseconds < 5_000, $"shown after {timer.ElapsedMilliseconds} ms");
      foreach (var turn in new[] { "shown", "in the end" })
      {
        var text = Text(new(shown.Replay, size)); var where = $"{drawings} drawings, {turn}";
        for (var n = 0; n < 12; n++) AssertCount(1, $"step.py\" mid-{n})", text, where);
        if (drawings > 2) for (var n = 0; n < 3; n++) AssertCount(1, $"step.py\" new-{n})", text, where);
        else { Assert.True(Count("result of new-2)", text) > 0, where); for (var n = 0; n < 2; n++) AssertCount(1, $"Sentence then-{n})", text, where); }
        AssertCount(1, "Claude Code v", text, where);
        if (turn == "shown") { await Task.Delay(4_000, ct.Token); shown = (await Send("snapshot")).Snapshot!; }
      }
      Assert.Equal(["160x1000", "160x9", "160x1000", "160x9"], File.ReadAllLines(File_("sizes")).Take(4));
    }
    finally
    {
      try { await Send("quit"); await running; } catch (Exception ex) when (ex is IOException or OperationCanceledException or TimeoutException) { }
      try { Directory.Delete(root.DirectoryPath, true); } catch (IOException) { }
    }
  }
}
