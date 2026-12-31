using System.Text.Json;
using TerminalDeck.Core.Accounts;
using TerminalDeck.Core.Sessions;
using TerminalDeck.Core.Storage;

namespace TerminalDeck.App.Integration;

public sealed partial class AppRuntime
{
  internal void PrepareTerminalLaunch(SessionDefinition definition)
  {
    if (definition.Provider != "claude" || definition.Purpose is not null || definition.ServerId is not null || definition.AccountId is null) return;
    var homeId = definition.AccountHome ?? Accounts.Get(definition.AccountId).HomeId;
    // AccountHomes resolves installed-package redirection in exactly the same
    // way as the terminal's launch planner. Personal remembered homes stay out.
    var home = AccountHomes.Resolve(Root, "claude", homeId, Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), StableChannel.IsStable(AppContext.BaseDirectory));
    var reason = ClaudeFirstRun.Prepare(home, definition.Cwd, ClaudeSetupTheme(), automatic: definition.Permission == "auto");
    if (reason is null) return;
    System.Diagnostics.Trace.WriteLine("Claude setup: " + reason);
    if (reason is not ("created" or "updated")) throw new InvalidOperationException("Claude’s setup could not be prepared (" + reason + "). Your message and choices are kept here.");
  }

  private string ClaudeSetupTheme()
  {
    try
    {
      var appearance = new JsonStateStore<JsonElement>(Root, "appearance").Load();
      if (appearance.ValueKind == JsonValueKind.Object && appearance.TryGetProperty("Theme", out var theme) && theme.ValueKind == JsonValueKind.String && theme.GetString() is "light" or "dark") return theme.GetString() ?? "dark";
      // The app's "Match Windows" choice follows AppsUseLightTheme too.
      return Microsoft.Win32.Registry.GetValue(@"HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize", "AppsUseLightTheme", 0) is int light && light != 0 ? "light" : "dark";
    }
    catch (Exception error) when (error is IOException or UnauthorizedAccessException or JsonException or System.Security.SecurityException)
    { System.Diagnostics.Trace.WriteLine("Claude setup: appearance-unavailable"); return "dark"; }
  }
}
