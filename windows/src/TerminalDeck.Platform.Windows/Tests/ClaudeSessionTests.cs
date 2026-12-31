using System.Text;
using TerminalDeck.Core.Accounts;
using TerminalDeck.Core.Platform;
using TerminalDeck.Core.Sessions;
using TerminalDeck.Core.Storage;

namespace TerminalDeck.Platform.Windows.Tests;

// The real Claude Code in the app's own terminal start: the app's launch plan, private account folder, tools address and
// Windows console. Never a sign-in of this PC's user: every account folder is new and lies in a scratch folder.
//   TD_CLAUDE_TOOLS     a folder with claude.exe          TD_CLAUDE_SCRATCH  a scratch folder
//   TD_CLAUDE_BASE_URL  a stand-in service on this PC (without it only the first screen is looked at)
//   TD_CLAUDE_KEY       a key made for tests, when the real service is to answer (never written to a file or the output)
public sealed class ClaudeSessionTests
{
  private static string Setting(string name) => Environment.GetEnvironmentVariable(name) ?? throw new InvalidOperationException("Set " + name + " to run the real Claude check.");

  [Trait("Group", "RealPc")] [Fact]
  public async Task A_new_account_opens_at_Claudes_box_without_a_first_question_and_typing_reaches_it()
  {
    await using var claude = await Running.StartAsync(null, null);
    // Nobody is signed in there: Claude says so itself, under its own box. Nothing is chosen, so no browser opens.
    var first = await claude.UntilAsync(text => text.Contains("Not logged in", StringComparison.OrdinalIgnoreCase) && text.Contains("auto mode", StringComparison.OrdinalIgnoreCase));
    claude.Keep("first-screen");
    foreach (var question in new[] { "Choose the text style", "fullscreen renderer", "trust this folder", "trust the files" }) Assert.DoesNotContain(question, first, StringComparison.OrdinalIgnoreCase);
    await claude.TypeAsync("typed by the check"); await claude.UntilAsync(text => text.Contains("typed by the check", StringComparison.Ordinal)); claude.Keep("typed");
    await claude.EndAsync();
  }

  [Trait("Group", "RealPc")] [Theory]
  [InlineData("Say hello.")]
  [InlineData("- say hello, this message begins with a dash")]
  public async Task The_first_message_is_answered_a_typed_one_too_and_ending_leaves_nothing(string message)
  {
    var url = Environment.GetEnvironmentVariable("TD_CLAUDE_BASE_URL"); var key = Environment.GetEnvironmentVariable("TD_CLAUDE_KEY");
    if (url is null && key is null) throw new InvalidOperationException("Set TD_CLAUDE_BASE_URL (a stand-in) or TD_CLAUDE_KEY.");
    await using var claude = await Running.StartAsync((key ?? "made-up-key-for-the-stand-in", key is null ? url : null), message);
    // The stand-in answers "Ready."; the real service is asked for a word of its own.
    await claude.UntilAsync(text => text.Contains(message[..9], StringComparison.Ordinal) && text.Contains('●')); claude.Keep("first-answer");
    await claude.TypeAsync("Second message typed here"); await claude.UntilAsync(text => text.Contains("Second message typed here", StringComparison.Ordinal));
    var before = claude.Text.Count(c => c == '●');
    await Task.Delay(300); await claude.TypeAsync("\r");
    var said = await claude.UntilAsync(text => text.Count(c => c == '●') > before); claude.Keep("second-answer");
    Assert.Contains("auto mode", said, StringComparison.OrdinalIgnoreCase);
    await claude.TypeAsync("/exit"); await Task.Delay(500); await claude.TypeAsync("\r");
    await claude.EndAsync(typed: true);
  }

  private sealed class Running : IAsyncDisposable
  {
    private readonly ConPtyProcess terminal; private readonly TerminalSheet sheet = new(new(110, 34)); private readonly object gate = new();
    private readonly CancellationTokenSource stop = new(TimeSpan.FromMinutes(3)); private readonly Task reading; private readonly WindowsCredentialStore secrets; private readonly AppDataRoot root; private readonly string? reference;
    private Running(ConPtyProcess terminal, AppDataRoot root, WindowsCredentialStore secrets, string? reference)
    {
      this.terminal = terminal; this.root = root; this.secrets = secrets; this.reference = reference;
      reading = Task.Run(async () =>
      {
        var decoder = Encoding.UTF8.GetDecoder(); var held = "";
        try
        {
          await foreach (var bytes in terminal.ReadOutputAsync(stop.Token))
          {
            var characters = new char[Encoding.UTF8.GetMaxCharCount(bytes.Length)]; var count = decoder.GetChars(bytes.Span, characters, false);
            lock (gate) { held += new string(characters, 0, count); held = held[sheet.Feed(held)..]; }
          }
        }
        catch (Exception error) when (error is IOException or OperationCanceledException) { }
      });
    }
    public static async Task<Running> StartAsync((string Key, string? Url)? api, string? message)
    {
      var root = AppDataRoot.Explicit(Path.Combine(Setting("TD_CLAUDE_SCRATCH"), Guid.NewGuid().ToString("N"))); WindowsPrivateDirectory.Ensure(root.DirectoryPath);
      var project = Directory.CreateDirectory(Path.Combine(root.DirectoryPath, "project")).FullName; var account = Guid.NewGuid().ToString("N");
      var secrets = new WindowsCredentialStore(root); string? reference = null;
      if (api is { } given)
      {
        reference = await new AccountCredentials(secrets, root).StoreAsync(Encoding.UTF8.GetBytes(given.Key));
        ApiAccountFiles.Write(root, account, new(ApiKinds.Anthropic, given.Url, CredentialReference: reference, CheckState: "valid"));
      }
      var definition = new SessionDefinition(Guid.NewGuid().ToString(), "claude", project, "Claude check", account, account, ConversationId: Guid.NewGuid().ToString(), InitialPrompt: message, Permission: "auto");
      new ConversationFiles(root).PrepareLaunch(definition);
      var launch = new WindowsProviderLaunchPlanner(root, Setting("TD_CLAUDE_TOOLS")).Plan(new(definition, Guid.NewGuid().ToString("N"), SessionState.Starting), false);
      if (api is { } secret) Assert.DoesNotContain(launch.Arguments, argument => argument.Contains(secret.Key, StringComparison.Ordinal));
      launch = launch with { Environment = new Dictionary<string, string>(launch.Environment, StringComparer.OrdinalIgnoreCase) { ["DISABLE_AUTOUPDATER"] = "1" } };
      return new((ConPtyProcess)await new ConPtyTerminalFactory().StartAsync(launch, new(110, 34)), root, secrets, reference);
    }
    public string Text { get { lock (gate) return string.Join('\n', sheet.Filled.Select(row => row.Text)); } }
    public async Task<string> UntilAsync(Func<string, bool> seen)
    {
      var deadline = DateTimeOffset.UtcNow.AddSeconds(60);
      while (DateTimeOffset.UtcNow < deadline) { var text = Text; if (seen(text)) return text; if (terminal.RootExited) break; await Task.Delay(100); }
      Keep("failed"); throw new Xunit.Sdk.XunitException((terminal.RootExited ? "Claude ended early. " : "Claude did not show it. ") + "Its screen:\n" + Text);
    }
    public async Task TypeAsync(string text) => await terminal.WriteAsync(Encoding.UTF8.GetBytes(text), stop.Token);
    public async Task EndAsync(bool typed = false)
    {
      if (typed) Assert.Equal(0, await terminal.WaitForExitAsync(stop.Token).WaitAsync(TimeSpan.FromSeconds(30)));
      await terminal.QuitAsync(stop.Token); await reading.WaitAsync(TimeSpan.FromSeconds(20));
      Assert.Equal(0, terminal.ActiveProcessCount);
    }
    public void Keep(string name) { if (Environment.GetEnvironmentVariable("TD_EVIDENCE_DIR") is { } folder) File.AppendAllText(Path.Combine(folder, "claude-" + name + ".txt"), Text + "\n=====\n", Encoding.UTF8); }
    public async ValueTask DisposeAsync()
    {
      await terminal.DisposeAsync(); stop.Dispose();
      if (reference is not null) await new AccountCredentials(secrets, root).DeleteAsync(reference);
      // Claude's own start of the app's tools bridge made this folder's session-host entry.
      await secrets.DeleteAsync($"{TerminalDeck.Core.Brand.Name}/{root.NamespaceId}/keeper/auth-v2");
      try { Directory.Delete(root.DirectoryPath, true); } catch (Exception error) when (error is IOException or UnauthorizedAccessException) { System.Diagnostics.Trace.WriteLine("Scratch left behind: " + error.GetType().Name); }
    }
  }
}
