using System.Diagnostics;
using System.Text.Json;
using TerminalDeck.Core.Hooks;
using TerminalDeck.Core.Storage;

namespace TerminalDeck.Platform.Windows.Tests;

public sealed class ProviderHookScriptTests : IDisposable
{
  private readonly string folder = Path.Combine(Path.GetTempPath(), "td-hook-envelope-" + Guid.NewGuid().ToString("N"));

  [Theory]
  [InlineData("claude", "Stop")]
  [InlineData("codex", "PreToolUse")]
  [InlineData("gemini", "BeforeTool")]
  public async Task AClosedAppStillLeavesTheLatestBoundedProviderStatus(string provider, string eventName)
  {
    var hooks = Directory.CreateDirectory(Path.Combine(folder, "hooks")).FullName;
    var script = Path.Combine(hooks, "send.ps1"); File.WriteAllText(script, ProviderHooksHost.Script);
    var id = Guid.NewGuid().ToString(); var before = DateTimeOffset.UtcNow;
    var start = new ProcessStartInfo("powershell.exe") { UseShellExecute = false, RedirectStandardInput = true, CreateNoWindow = true };
    foreach (var arg in new[] { "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", script,
      "-Endpoint", Path.Combine(hooks, "not-running.json"), "-Provider", provider, "-EventName", eventName }) start.ArgumentList.Add(arg);
    start.Environment["DECK_SESSION_ID"] = id;
    for (var attempt = 0; attempt < 2; attempt++)
    {
      using var process = Process.Start(start) ?? throw new IOException("The synthetic offline hook could not start.");
      await process.StandardInput.WriteAsync(JsonSerializer.Serialize(new { session_id = "synthetic-conversation-" + attempt, cwd = new string('x', 5000), tool_result = new string('x', 250_000) }));
      process.StandardInput.Close();
      await process.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(15));
      Assert.Equal(0, process.ExitCode);
    }
    var saved = Path.Combine(hooks, "observations", id + ".json");
    Assert.True(new FileInfo(saved).Length < 65536);
    using var document = JsonDocument.Parse(File.ReadAllBytes(saved)); var observation = document.RootElement;
    Assert.Equal(provider, observation.GetProperty("provider").GetString());
    Assert.Equal(eventName, observation.GetProperty("event").GetString());
    Assert.Equal(id, observation.GetProperty("deckSession").GetString());
    Assert.Equal("synthetic-conversation-1", observation.GetProperty("conversation").GetString());
    Assert.Equal(JsonValueKind.Null, observation.GetProperty("folder").ValueKind);
    Assert.InRange(observation.GetProperty("at").GetDateTimeOffset(), before, DateTimeOffset.UtcNow);
    Assert.Single(Directory.GetFiles(Path.GetDirectoryName(saved)!));
  }

  [Theory]
  [InlineData(250_000, false)]
  [InlineData(2_500_000, false)]
  [InlineData(250_000, true)]
  public async Task LargeToolEventsReachTheListenerWithOnlyBoundedIdentity(int size, bool oversizedIdentity)
  {
    var root = AppDataRoot.Explicit(folder);
    using var host = new ProviderHooksHost(root);
    var received = new TaskCompletionSource<ProviderHookEvent>(TaskCreationOptions.RunContinuationsAsynchronously);
    host.Received += observation => received.TrySetResult(observation);
    var start = new ProcessStartInfo("powershell.exe") { UseShellExecute = false, RedirectStandardInput = true, CreateNoWindow = true };
    foreach (var arg in new[] { "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", Path.Combine(folder, "hooks", "send.ps1"),
      "-Endpoint", Path.Combine(folder, "hooks", "endpoint.json"), "-Provider", "claude", "-EventName", "PostToolUse" }) start.ArgumentList.Add(arg);
    start.Environment["DECK_SESSION_ID"] = "synthetic-deck-session";
    using var process = Process.Start(start) ?? throw new IOException("The synthetic hook could not start.");
    await process.StandardInput.WriteAsync(JsonSerializer.Serialize(new { session_id = "synthetic-conversation", cwd = oversizedIdentity ? new string('x', 5000) : "synthetic-folder", tool_result = new string('x', size) }));
    process.StandardInput.Close();
    await process.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(15));
    var observation = await received.Task.WaitAsync(TimeSpan.FromSeconds(10));
    Assert.Equal("synthetic-deck-session", observation.SessionId);
    Assert.Equal("synthetic-conversation", observation.ConversationId);
    Assert.Equal(oversizedIdentity ? null : "synthetic-folder", observation.Folder);
    Assert.Equal(0, process.ExitCode);
  }

  [Theory]
  [InlineData("claude", "Stop", "last_assistant_message", "Zwei Zeilen,\nund ein \"Ende\".", true)]
  [InlineData("gemini", "AfterAgent", "prompt_response", "Done.", true)]
  [InlineData("claude", "Stop", "last_assistant_message", " \n", false)]
  [InlineData("claude", "Stop", "last_assistant_message", "API Error: 402 payment required", false)]
  [InlineData("claude", "StopFailure", "last_assistant_message", "Done.", false)]
  public async Task Only_a_finished_turn_with_a_real_answer_says_so_and_the_answer_is_never_saved(string provider, string eventName, string field, string answer, bool answered)
  {
    var root = AppDataRoot.Explicit(folder); using var host = new ProviderHooksHost(root);
    var received = new TaskCompletionSource<ProviderHookEvent>(TaskCreationOptions.RunContinuationsAsynchronously);
    host.Received += observation => received.TrySetResult(observation);
    var id = Guid.NewGuid().ToString();
    var start = new ProcessStartInfo("powershell.exe") { UseShellExecute = false, RedirectStandardInput = true, CreateNoWindow = true };
    foreach (var arg in new[] { "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", Path.Combine(folder, "hooks", "send.ps1"),
      "-Endpoint", Path.Combine(folder, "hooks", "endpoint.json"), "-Provider", provider, "-EventName", eventName }) start.ArgumentList.Add(arg);
    start.Environment["DECK_SESSION_ID"] = id;
    using var process = Process.Start(start) ?? throw new IOException("The synthetic hook could not start.");
    await process.StandardInput.WriteAsync(JsonSerializer.Serialize(new Dictionary<string, string> { ["session_id"] = "synthetic", [field] = answer })); process.StandardInput.Close();
    var observation = await received.Task.WaitAsync(TimeSpan.FromSeconds(20)); await process.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(15));
    Assert.Equal(answered, observation.Answered);
    using var saved = JsonDocument.Parse(File.ReadAllBytes(Path.Combine(folder, "hooks", "observations", id + ".json"))); Assert.False(saved.RootElement.TryGetProperty("answer", out _));
  }

  public void Dispose() { if (Directory.Exists(folder)) Directory.Delete(folder, true); }
}
