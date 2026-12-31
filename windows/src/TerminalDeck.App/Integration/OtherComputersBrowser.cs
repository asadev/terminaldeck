using System.Text.Json;
using TerminalDeck.Core.Browser;
using TerminalDeck.Core.Mcp;

namespace TerminalDeck.App.Integration;

public sealed partial class OtherComputersService
{
  private McpDoor? browserDoor;
  private McpCallerAuthority? browserAuthority;
  private readonly object browserCallerGate = new();
  private readonly Dictionary<(string Computer, string Session), (McpRegistration Registration, string CallerId)> browserCallers = [];
  private readonly SemaphoreSlim browserCalls = new(8, 8);
  public bool DrivesBrowser(string id) => saved.TryGetValue(id, out var row) && row.DrivesWindows;
  public void BindBrowserDoor(McpDoor door, McpCallerAuthority? authority = null)
  {
    lock (browserCallerGate)
    {
      if (browserDoor is { } previous)
        foreach (var caller in browserCallers.Values)
        {
          browserAuthority?.Revoke(previous, caller.CallerId);
          previous.Revoke(caller.Registration.Id);
        }
      browserCallers.Clear(); browserDoor = door; browserAuthority = authority;
    }
    _ = ConnectSavedAsync();
  }
  private async Task ConnectSavedAsync()
  {
    foreach (var id in saved.Keys)
    {
      if (lifetime.IsCancellationRequested) return;
      wanted.TryAdd(id, 0);
      if (!RemoteAllowed) continue;
      try { await ConnectAsync(id, lifetime.Token, automatic: true); }
      catch (Exception ex) when (ex is not OutOfMemoryException) { }
    }
  }
  public async Task SetBrowserConsentAsync(string id, bool allowed)
  {
    RequirePaidAccess();
    await mutations.WaitAsync();
    try
    {
      RequirePaidAccess();
      if (!saved.TryGetValue(id, out var row)) throw new ArgumentException("Choose a paired computer.");
      saved[id] = row with { DrivesWindows = allowed };
      try { Save(); } catch { saved[id] = row; throw; }
      if (!allowed) RevokeBrowser(id);
    }
    finally { mutations.Release(); }
    Changed?.Invoke();
  }
  private void RevokeBrowser(string id)
  {
    lock (browserCallerGate)
      foreach (var caller in browserCallers.Where(c => c.Key.Computer == id).ToArray())
      {
        browserCallers.Remove(caller.Key);
        if (browserDoor is not { } door) continue;
        browserAuthority?.Revoke(door, caller.Value.CallerId);
        door.Revoke(caller.Value.Registration.Id);
      }
  }
  private McpRegistration RegisterBrowserCaller(BrowserRemoteSessionScope scope, string[] tools, CancellationToken ct)
  {
    lock (browserCallerGate)
    {
      ct.ThrowIfCancellationRequested();
      var door = browserDoor ?? throw new McpRefusal("The browser connection is not ready.");
      if (!scope.Has("sessions", scope.SessionId)) throw new McpRefusal("This remote session is no longer current.");
      var key = (scope.ComputerId, scope.RemoteSessionId);
      if (browserCallers.TryGetValue(key, out var kept))
      {
        try
        {
          _ = door.Lifetime(kept.Registration.Id);
          if (browserAuthority is null || ReferenceEquals(browserAuthority.Current(kept.CallerId), kept.Registration)) return kept.Registration;
        }
        catch (McpRefusal) { System.Diagnostics.Trace.WriteLine("Remote browser caller expired; provisioning a fresh caller."); }
        browserAuthority?.Revoke(door, kept.CallerId);
        door.Revoke(kept.Registration.Id); browserCallers.Remove(key);
      }
      McpRegistration registration;
      if (browserAuthority is { } authority)
        registration = authority.Provision(door, new(scope.SessionId, scope.SessionId, null, AiPermissionMode.Ask,
          tools, [McpTier.Read, McpTier.Act, McpTier.Alter], ["sessions:" + scope.SessionId], Scope: scope),
          _ => scope.Has("sessions", scope.SessionId));
      else
        // Custom permission brokers can use the same scoped door directly.
        registration = door.RegisterCaller(new(scope.SessionId, scope.SessionId, scope.ComputerId, true, AiPermissionMode.Ask,
          tools, [McpTier.Read, McpTier.Act, McpTier.Alter], ["sessions:" + scope.SessionId], DateTimeOffset.UtcNow.AddHours(8), Scope: scope),
          (_, _, _, _, _) => ValueTask.FromResult(scope.Has("sessions", scope.SessionId)));
      browserCallers.Add(key, (registration, scope.SessionId));
      return registration;
    }
  }
  private async Task ServeBrowserAsync(string id, JsonElement frame, CancellationToken ct)
  {
    var request = Text(frame, "id", "");
    if (request.Length is < 1 or > 64) return;
    bool entered = false;
    try
    {
      if (!await browserCalls.WaitAsync(0, ct)) throw new McpRefusal("Too many browser calls are pending.");
      entered = true;
      var session = Text(frame, "session", "");
      bool Allowed() => PaidAllowed && DrivesBrowser(id) && Connection(id)?.State == "Online" && Services(id).Sessions.Any(s => Text(s, "id", "") == session);
      if (!Allowed() || browserDoor is not { } door) throw new McpRefusal("Allow this computer's sessions to use browser windows here first.");
      var tools = new[] { "browser.open", "browser.close", "browser.windows", "browser.page", "browser.read", "browser.step", "browser.batch", "browser.profiles", "browser.history", "browser.workspace.read", "browser.workspace.change" };
      var tool = Text(frame, "tool", "").Replace('_', '.');
      if (!tools.Contains(tool)) throw new McpRefusal("This is not a supported browser tool.");
      var scope = new BrowserRemoteSessionScope(id, session, Allowed);
      var registration = RegisterBrowserCaller(scope, tools, ct);
      var encoded = Text(frame, "args", "");
      if (System.Text.Encoding.UTF8.GetByteCount(encoded) > 16384) throw new McpRefusal("Browser arguments are too large.");
      using var arguments = JsonDocument.Parse(encoded);
      var answer = await door.CallAsync(registration.Id, tool, scope.MapArguments(arguments.RootElement), ct);
      var body = answer.GetRawText();
      if (System.Text.Encoding.UTF8.GetByteCount(body) > 49152) throw new McpRefusal("The browser answer is too large for this connection. Ask for a smaller selector or text limit.");
      await SendAsync(id, new { t = "window.result", id = request, ok = true, body }, ct);
    }
    catch (Exception ex) when (ex is not OutOfMemoryException)
    {
      try { await SendAsync(id, new { t = "window.result", id = request, ok = false, body = JsonSerializer.Serialize(new { message = ex.Message }) }, ct); } catch (Exception sendError) when (sendError is not OutOfMemoryException) { }
    }
    finally { if (entered) browserCalls.Release(); }
  }
}
