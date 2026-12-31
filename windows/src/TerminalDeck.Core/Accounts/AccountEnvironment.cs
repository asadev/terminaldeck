namespace TerminalDeck.Core.Accounts;

public static class AccountEnvironment
{
  public static Dictionary<string, string> Apply(string provider, string home, IReadOnlyDictionary<string, string> inherited)
  {
    var variable = provider switch { "claude" => "CLAUDE_CONFIG_DIR", "codex" => "CODEX_HOME", "gemini" => "GEMINI_CLI_HOME", _ => throw new ArgumentException("Choose a coding AI.") };
    var result = new Dictionary<string, string>(inherited, StringComparer.OrdinalIgnoreCase);
    // Where a person installed Git Bash is no sign-in: without it Claude cannot run its commands on such a PC.
    result.TryGetValue(GitBashVariable, out var gitBash);
    foreach (var key in result.Keys.Where(name => new[] { "ANTHROPIC_", "CLAUDE_", "OPENAI_", "CODEX_", "GEMINI_", "GOOGLE_" }
      .Any(prefix => name.StartsWith(prefix, StringComparison.OrdinalIgnoreCase)
        || name.StartsWith("INPUT_" + prefix, StringComparison.OrdinalIgnoreCase))).ToArray()) result.Remove(key);
    result.Remove(ApiAccountEnvironment.CompatibleKeyVariable);
    if (gitBash is { Length: > 0 }) result[GitBashVariable] = gitBash;
    if (provider != "claude" || !UsesClaudesOwnFolders(home, inherited)) result[variable] = home;
    if (provider == "claude" && ClaudeFirstRun.Prepare(home) is { } reason)
      System.Diagnostics.Trace.WriteLine("Claude first run: " + reason);
    return result;
  }
  private const string GitBashVariable = "CLAUDE_CODE_GIT_BASH_PATH";

  // The person's own Claude login: Claude keeps who is signed in, their tools and their answered questions in
  // %USERPROFILE%\.claude.json, BESIDE the .claude folder. Naming that same folder in CLAUDE_CONFIG_DIR makes Claude look
  // for .claude\.claude.json instead: the login has no email, so the app calls a signed-in person signed out. As on the
  // Mac, their own login gets no CLAUDE_CONFIG_DIR. Only a login made while the app still named the folder (its email is
  // in the inner file alone) stays where it is.
  public static bool UsesClaudesOwnFolders(string home, IReadOnlyDictionary<string, string> environment)
  {
    var profile = environment.FirstOrDefault(p => p.Key.Equals("USERPROFILE", StringComparison.OrdinalIgnoreCase)).Value;
    if (string.IsNullOrEmpty(profile) || !Path.IsPathFullyQualified(profile) ||
        !string.Equals(TerminalDeck.Core.Storage.RealFolder.Of(home), TerminalDeck.Core.Storage.RealFolder.Of(Path.Combine(profile, ".claude")), StringComparison.OrdinalIgnoreCase)) return false;
    return HasLogin(Path.Combine(profile, ".claude.json")) || !HasLogin(Path.Combine(home, ".claude.json"));
  }
  private static bool HasLogin(string file)
  {
    try
    {
      if (!File.Exists(file) || new FileInfo(file).Length > 32 * 1024 * 1024) return false;
      using var stream = new FileStream(file, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
      using var document = System.Text.Json.JsonDocument.Parse(stream);
      return document.RootElement.ValueKind == System.Text.Json.JsonValueKind.Object && document.RootElement.TryGetProperty("oauthAccount", out var account) &&
        account.ValueKind == System.Text.Json.JsonValueKind.Object && account.TryGetProperty("emailAddress", out var email) &&
        email.ValueKind == System.Text.Json.JsonValueKind.String && !string.IsNullOrWhiteSpace(email.GetString());
    }
    catch (Exception error) when (error is IOException or UnauthorizedAccessException or System.Text.Json.JsonException)
    { System.Diagnostics.Trace.WriteLine("Claude login: one of its files could not be read."); return false; }
  }
}
