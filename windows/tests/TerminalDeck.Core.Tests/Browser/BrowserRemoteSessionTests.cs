using System.Text.Json;
using TerminalDeck.App.Integration;
using TerminalDeck.Core.Browser;
using TerminalDeck.Core.Mcp;
using TerminalDeck.Core.Storage;
using TerminalDeck.Core.Tests.Mcp;
using TerminalDeck.Core.Tests.Sessions;

namespace TerminalDeck.Core.Tests.Browser
{
public sealed class BrowserRemoteSessionTests
{
  private static JsonElement J(object value) => JsonSerializer.SerializeToElement(value);
  private static readonly string[] Tools = ["browser.open", "browser.close", "browser.windows", "browser.read", "browser.page", "browser.profiles", "browser.workspace.read"];
  private static McpRegistration Register(McpDoor door, BrowserRemoteSessionScope scope) => door.RegisterCaller(
    new(scope.SessionId, scope.SessionId, scope.ComputerId, true, AiPermissionMode.Ask, Tools,
      [McpTier.Read, McpTier.Act, McpTier.Alter], [], DateTimeOffset.UtcNow.AddHours(1), Scope: scope),
    (_, _, _, _, _) => ValueTask.FromResult(true));

  [Fact]
  public Task ProductionBrokerOpensOwnRemotePageAndRevokeClearsBothRegistrationMaps()
    => OtherComputersService.ProveRemoteBrowserAuthorityAsync();

  [Fact]
  public Task ConcurrentRemoteCallsProvisionOnlyOneAuthorityRegistration()
    => OtherComputersService.ProveRemoteBrowserRegistrationRaceAsync();

  [Theory]
  [InlineData("computer-one", "session-two")]
  [InlineData("computer-two", "session-one")]
  public async Task RemoteCallersOpenOwnPagesAndCannotReadOrCloseEachOthersOrThePersonsPage(string secondComputer, string secondSession)
  {
    var door = new McpDoor(new FakePermission()); var factory = new FakeBrowserFactory();
    await using var browser = new BrowserModel(new MemoryState<BrowserState>(), factory, new FakeBrowserStorage());
    var person = await browser.OpenAsync("https://example.test/person");
    var localLookups = 0;
    BrowserTools.RegisterWithSessionLookup(door, browser, _ => { localLookups++; throw new KeyNotFoundException("Not a local session."); });
    var first = new BrowserRemoteSessionScope("computer-one", "session-one", () => true);
    var second = new BrowserRemoteSessionScope(secondComputer, secondSession, () => true);
    var a = Register(door, first); var b = Register(door, second);
    await door.CallAsync(a.Id, "browser.open", first.MapArguments(J(new { url = "https://example.test/first", sessionId = "session-one" })));
    await door.CallAsync(b.Id, "browser.windows", second.MapArguments(J(new { action = "open", url = "https://example.test/second", sessionId = secondSession })));
    var own = Assert.Single(browser.Read().Tabs, t => t.SessionId == first.SessionId);
    var other = Assert.Single(browser.Read().Tabs, t => t.SessionId == second.SessionId);
    Assert.Equal(0, localLookups); Assert.Equal(person.Id, browser.Read().SelectedTabId);
    var listed = await door.CallAsync(a.Id, "browser.windows", J(new { action = "list" }));
    Assert.Equal(own.Id, Assert.Single(listed.EnumerateArray()).GetProperty("Id").GetString());
    await door.CallAsync(a.Id, "browser.read", J(new { window = own.Id }));
    foreach (var foreign in new[] { other.Id, person.Id })
    {
      await Assert.ThrowsAsync<McpRefusal>(() => door.CallAsync(a.Id, "browser.read", J(new { window = foreign })).AsTask());
      await Assert.ThrowsAsync<McpRefusal>(() => door.CallAsync(a.Id, "browser.close", J(new { window = foreign })).AsTask());
    }
    await Assert.ThrowsAsync<McpRefusal>(() => door.CallAsync(b.Id, "browser.page", J(new { window = own.Id, action = "reload" })).AsTask());
    Assert.Single(factory.Created.Single(p => p.Options.TabId == own.Id).Page.Actions);
    Assert.Empty(factory.Created.Single(p => p.Options.TabId == other.Id).Page.Actions);
    Assert.Empty(factory.Created.Single(p => p.Options.TabId == person.Id).Page.Actions);
    Assert.Equal(3, browser.Read().Tabs.Length);
  }

  [Fact]
  public async Task RemoteCallerCannotBecomeManagerOrReplaceItsSessionClaim()
  {
    var door = new McpDoor(new FakePermission());
    await using var browser = new BrowserModel(new MemoryState<BrowserState>(), new FakeBrowserFactory(), new FakeBrowserStorage());
    BrowserTools.RegisterWithSessionLookup(door, browser, _ => throw new KeyNotFoundException());
    var scope = new BrowserRemoteSessionScope("computer", "mine", () => true); var caller = Register(door, scope);
    Assert.Throws<McpRefusal>(() => scope.MapArguments(J(new { sessionId = "someone-else", url = "about:blank" })));
    Assert.Throws<McpRefusal>(() => scope.MapArguments(J(new { sessionId = scope.SessionId, url = "about:blank" })));
    await Assert.ThrowsAsync<McpRefusal>(() => door.CallAsync(caller.Id, "browser.open", J(new { url = "about:blank", sessionId = "someone-else" })).AsTask());
    await Assert.ThrowsAsync<McpRefusal>(() => door.CallAsync(caller.Id, "browser.profiles", J(new { action = "list" })).AsTask());
    await Assert.ThrowsAsync<McpRefusal>(() => door.CallAsync(caller.Id, "browser.workspace.read", J(new { command = "settings" })).AsTask());
    Assert.Empty(browser.Read().Tabs);
    Assert.True(scope.Has("sessions", scope.SessionId)); Assert.True(scope.Has("chats", scope.SessionId));
    Assert.False(scope.Has("sessions", "mine")); Assert.False(scope.Has("sessions", "*"));
    Assert.False(scope.Has("browser", "*")); Assert.False(scope.Has("settings", "browser"));
  }

  [Fact]
  public async Task RevokedRemoteSessionLosesAccessToItsAlreadyOpenPage()
  {
    var live = true; var door = new McpDoor(new FakePermission()); var factory = new FakeBrowserFactory();
    await using var browser = new BrowserModel(new MemoryState<BrowserState>(), factory, new FakeBrowserStorage());
    BrowserTools.RegisterWithSessionLookup(door, browser, _ => throw new KeyNotFoundException());
    var scope = new BrowserRemoteSessionScope("computer", "mine", () => live); var caller = Register(door, scope);
    await door.CallAsync(caller.Id, "browser.open", J(new { url = "https://example.test/own" }));
    var tab = Assert.Single(browser.Read().Tabs); live = false;
    await Assert.ThrowsAsync<McpRefusal>(() => door.CallAsync(caller.Id, "browser.read", J(new { window = tab.Id })).AsTask());
    await Assert.ThrowsAsync<McpRefusal>(() => door.CallAsync(caller.Id, "browser.open", J(new { url = "https://example.test/new" })).AsTask());
    Assert.False(scope.Has("profiles", "default")); Assert.Empty(factory.Created[0].Page.Actions); Assert.Single(browser.Read().Tabs);
  }

  [Fact]
  public async Task OrdinaryLocalCallerStillRequiresTheLocalSessionLookup()
  {
    var door = new McpDoor(new FakePermission()); var lookups = 0;
    await using var browser = new BrowserModel(new MemoryState<BrowserState>(), new FakeBrowserFactory(), new FakeBrowserStorage());
    BrowserTools.RegisterWithSessionLookup(door, browser, _ => { lookups++; throw new KeyNotFoundException("Local session is gone."); });
    var caller = door.RegisterCaller(McpTests.Grant("browser.open") with
    { SessionId = "local", Resources = ["sessions:local", "profiles:default", "origins:https://example.test"] }, (_, _, _, _, _) => ValueTask.FromResult(true));
    await Assert.ThrowsAsync<KeyNotFoundException>(() => door.CallAsync(caller.Id, "browser.open", J(new { url = "https://example.test/local" })).AsTask());
    Assert.Equal(1, lookups); Assert.Empty(browser.Read().Tabs);
  }

  [Fact]
  public void RemoteBindingIsStableAndDoesNotConfuseComputerAndSessionBoundaries()
  {
    var original = new BrowserRemoteSessionScope("computer:one", "session", () => true);
    Assert.Equal(original.SessionId, new BrowserRemoteSessionScope("computer:one", "session", () => true).SessionId);
    Assert.NotEqual(original.SessionId, new BrowserRemoteSessionScope("computer", "one:session", () => true).SessionId);
    Assert.InRange(original.SessionId.Length, 1, 128);
    var args = original.MapArguments(J(new { sessionId = "session", window = "W7", url = "https://example.test" }));
    Assert.Equal(original.SessionId, args.GetProperty("sessionId").GetString());
    Assert.Equal("W7", args.GetProperty("window").GetString()); Assert.Equal("https://example.test", args.GetProperty("url").GetString());
  }
}
}

namespace TerminalDeck.App.Integration
{
  public sealed partial class OtherComputersService
  {
    internal static async Task ProveRemoteBrowserAuthorityAsync()
    {
      var authority = new McpCallerAuthority(); var door = new McpDoor(authority);
      await using var service = new OtherComputersService(AppDataRoot.Explicit(Path.Combine(Path.GetTempPath(), "td-browser-authority-" + Guid.NewGuid().ToString("N"))));
      service.BindBrowserDoor(door, authority);
      await using var browser = new BrowserModel(new MemoryState<BrowserState>(), new TerminalDeck.Core.Tests.Browser.FakeBrowserFactory(), new TerminalDeck.Core.Tests.Browser.FakeBrowserStorage());
      BrowserTools.RegisterWithSessionLookup(door, browser, _ => throw new KeyNotFoundException("Remote binding is not local."));
      var human = await browser.OpenAsync("https://example.test/person");
      var scope = new BrowserRemoteSessionScope("computer", "remote-session", () => true);
      string[] tools = ["browser.open", "browser.close", "browser.read", "browser.step"];
      var registration = service.RegisterBrowserCaller(scope, tools, default);
      var policy = Assert.Single(authority.List());
      Assert.Equal(scope.SessionId, policy.SessionId); Assert.Same(scope, policy.Scope);
      Assert.Equal(["sessions:" + scope.SessionId], policy.Resources);
      await door.CallAsync(registration.Id, "browser.open", scope.MapArguments(JsonSerializer.SerializeToElement(new { url = "https://example.test/own", sessionId = "remote-session" })));
      var own = Assert.Single(browser.Read().Tabs, t => t.SessionId == scope.SessionId);
      await door.CallAsync(registration.Id, "browser.step", JsonSerializer.SerializeToElement(new { window = own.Id, verb = "click", selector = "button" }));
      await Assert.ThrowsAsync<McpRefusal>(() => door.CallAsync(registration.Id, "browser.read", JsonSerializer.SerializeToElement(new { window = human.Id })).AsTask());
      service.RevokeBrowser("computer");
      Assert.Empty(authority.List()); Assert.Empty(service.browserCallers);
      await Assert.ThrowsAsync<McpRefusal>(() => door.CallAsync(registration.Id, "browser.read", JsonSerializer.SerializeToElement(new { window = own.Id })).AsTask());
      var renewed = service.RegisterBrowserCaller(scope, tools, default);
      Assert.NotEqual(registration.Id, renewed.Id); Assert.Single(authority.List());
      await door.CallAsync(renewed.Id, "browser.close", JsonSerializer.SerializeToElement(new { window = own.Id }));
      Assert.Equal(human.Id, Assert.Single(browser.Read().Tabs).Id);
      service.RevokeBrowser("computer"); Assert.Empty(authority.List());
    }

    internal static async Task ProveRemoteBrowserRegistrationRaceAsync()
    {
      var authority = new McpCallerAuthority(); var door = new McpDoor(authority);
      await using var service = new OtherComputersService(AppDataRoot.Explicit(Path.Combine(Path.GetTempPath(), "td-browser-registration-" + Guid.NewGuid().ToString("N"))));
      service.BindBrowserDoor(door, authority);
      var scope = new BrowserRemoteSessionScope("computer", "remote-session", () => true);
      var registrations = await Task.WhenAll(Enumerable.Range(0, 8).Select(_ => Task.Run(() => service.RegisterBrowserCaller(scope, ["browser.open"], default))));
      Assert.Single(authority.List()); Assert.Single(service.browserCallers);
      Assert.All(registrations, registration => Assert.Same(registrations[0], registration));
      service.RevokeBrowser("computer"); Assert.Empty(authority.List()); Assert.Empty(service.browserCallers);
      using var stopped = new CancellationTokenSource(); stopped.Cancel();
      Assert.Throws<OperationCanceledException>(() => service.RegisterBrowserCaller(scope, ["browser.open"], stopped.Token));
      Assert.Empty(authority.List()); Assert.Empty(service.browserCallers);
    }
  }
}
