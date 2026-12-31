using System.Text.Json;
using System.Threading.Channels;
using TerminalDeck.App.Integration;
using TerminalDeck.Core.Computers;
using TerminalDeck.Core.Storage;

namespace TerminalDeck.Core.Tests.Integration
{
  public sealed class OtherComputersParityTests
  {
    [Fact] public Task OldReaderLeavesNewConnectionAndItsWorkAlone() => OtherComputersService.ProveOldReaderAsync();
    [Fact] public Task RefusedApprovalDoesNotEnterAutomaticRetry() => OtherComputersService.ProveRefusalAsync();
    [Fact] public Task AReplyFromOneComputerCannotCompleteAnotherComputersRequest() => OtherComputersService.ProveReplyIdentityAsync();
    [Fact] public Task RemoteBrowserCallerCannotCloseAnotherSessionsPage() => OtherComputersService.ProveBrowserSessionIsolationAsync();
    [Fact] public Task OnePhysicalComputerHasOneCoveredListRow() => OtherComputersService.ProveOneComputerRowAsync();
    [Fact] public Task QueuedAutomaticConnectHonorsANewApprovalRefusal() => OtherComputersService.ProveQueuedRefusalAsync();
    [Fact] public Task AHiddenOnlineRouteKeepsItsRequestsAndSessionSnapshot() => OtherComputersService.ProveHiddenRouteHealthAsync();
  }
}

namespace TerminalDeck.App.Integration
{
  public sealed partial class OtherComputersService
  {
    private static OtherComputersService ScratchService() => new(AppDataRoot.Explicit(Path.Combine(Path.GetTempPath(), "td-computer-test-" + Guid.NewGuid().ToString("N"))));
    internal static async Task ProveQueuedRefusalAsync()
    {
      await using var service = ScratchService(); await service.mutations.WaitAsync();
      var queued = service.ConnectAsync("computer", automatic: true);
      Assert.False(queued.IsCompleted); service.ApprovalRefused("computer"); service.mutations.Release();
      await queued; Assert.False(service.wanted.ContainsKey("computer"));
    }
    internal static async Task ProveHiddenRouteHealthAsync()
    {
      await using var service = ScratchService(); var key = new byte[32]; key[0] = 1;
      var account = TerminalDeck.Core.Remote.ReachGuest.LinkId("account");
      service.saved["paired"] = new("paired", new(TerminalDeck.Core.Remote.RelayEndpoint.Default, "same-host", key, "Computer", "windows"), new byte[32], "synthetic");
      service.accountIdentities[account] = new(account, "same-host", key);
      service.views["paired"] = new("paired", "Computer", "windows", "Online", null, [], []);
      service.views[account] = new(account, "Computer", "windows", "Online", null, [], []);
      var reply = new TaskCompletionSource<JsonElement>(); service.pending[("paired", "waiting")] = ("rid", ["reply"], reply);
      service.wanted["paired"] = 0;
      Assert.DoesNotContain(service.PresentationList(), c => c.Id == "paired");
      service.Nudge(); Assert.False(reply.Task.IsCompleted);
    }
    internal static async Task ProveBrowserSessionIsolationAsync()
    {
      await using var service = ScratchService();
      var factory = new TerminalDeck.Core.Tests.Browser.FakeBrowserFactory();
      await using var browser = new TerminalDeck.Core.Browser.BrowserModel(new TerminalDeck.Core.Tests.Sessions.MemoryState<TerminalDeck.Core.Browser.BrowserState>(), factory, new TerminalDeck.Core.Tests.Browser.FakeBrowserStorage());
      var other = await browser.OpenAsync("https://example.test/other", sessionId: "local-other");
      var door = new TerminalDeck.Core.Mcp.McpDoor(new TerminalDeck.Core.Tests.Mcp.FakePermission());
      TerminalDeck.Core.Browser.BrowserTools.RegisterWithSessionLookup(door, browser, _ => throw new KeyNotFoundException());
      service.browserDoor = door;
      service.saved["computer"] = new("computer", new(TerminalDeck.Core.Remote.RelayEndpoint.Default, "host", new byte[32], "Computer", "windows"), new byte[32], "synthetic", true);
      service.views["computer"] = new("computer", "Computer", "windows", "Online", null, [], []);
      service.AcceptSnapshot("computer", JsonSerializer.SerializeToElement(new { t = "sessions", sessions = new[] { new { id = "remote-session" } } }));
      await service.ServeBrowserAsync("computer", JsonSerializer.SerializeToElement(new { id = "request", session = "remote-session", tool = "browser.close", args = JsonSerializer.Serialize(new { window = other.Id }) }), default);
      Assert.Contains(browser.Read().Tabs, t => t.Id == other.Id);
    }
    internal static async Task ProveOneComputerRowAsync()
    {
      await using var service = ScratchService();
      var key = new byte[32]; key[0] = 1;
      service.saved["paired"] = new("paired", new(TerminalDeck.Core.Remote.RelayEndpoint.Default, "same-host", key, "Computer", "windows"), new byte[32], "synthetic");
      var account = TerminalDeck.Core.Remote.ReachGuest.LinkId("account");
      service.accountIdentities[account] = new(account, "same-host", key);
      service.views["paired"] = new("paired", "Computer", "windows", "Online", null, [], []);
      service.views[account] = new(account, "Computer", "windows", "Online", null, [], []);
      Assert.Single(service.PresentationList());
      Assert.Equal(2, service.List().Count);
      Assert.NotNull(service.Connection("paired")); Assert.NotNull(service.Connection(account));
    }
    internal static async Task ProveOldReaderAsync()
    {
      await using var service = ScratchService();
      var old = new ComputerChannel(); await old.DisposeAsync();
      var replacement = new ComputerChannel(); using var replacementStop = new CancellationTokenSource();
      using var upload = new CancellationTokenSource(); using var oldStop = new CancellationTokenSource();
      service.links["computer"] = (replacement, replacementStop);
      service.views["computer"] = new("computer", "Computer", "windows", "Online", null, [], []);
      service.uploads["computer"] = ("new-upload", upload);
      var reply = new TaskCompletionSource<JsonElement>(TaskCreationOptions.RunContinuationsAsynchronously);
      service.pending[("computer", "new-request")] = ("rid", ["reply"], reply);
      try
      {
        await service.ReadAsync("computer", old, oldStop);
        Assert.Equal("Online", service.views["computer"].State);
        Assert.Same(replacement, service.links["computer"].Channel);
        Assert.False(upload.IsCancellationRequested);
        Assert.False(reply.Task.IsCompleted);
      }
      finally { service.uploads.TryRemove("computer", out _); service.links.Remove("computer"); await replacement.DisposeAsync(); }
    }
    internal static async Task ProveRefusalAsync()
    {
      await using var service = ScratchService();
      var channel = new ComputerChannel(); using var stop = new CancellationTokenSource();
      // Use the production handshake so ReceiveAsync has its normal transport
      // precondition, then feed only a synthetic post-handshake error frame.
      using var host = TerminalDeck.Core.Remote.NoiseIdentity.Generate();
      using var guest = TerminalDeck.Core.Remote.NoiseIdentity.Generate();
      var start = TerminalDeck.Core.Remote.NoiseChannel.Start(guest, host.PublicKey);
      using var pendingHandshake = start.Pending;
      var response = TerminalDeck.Core.Remote.NoiseChannel.Respond(host, start.Message, [guest.PublicKey]);
      using var answeringTransport = response.Transport;
      var transport = TerminalDeck.Core.Remote.NoiseChannel.Finish(start.Pending, response.Reply);
      typeof(ComputerChannel).GetField("transport", System.Reflection.BindingFlags.Instance | System.Reflection.BindingFlags.NonPublic)!.SetValue(channel, transport);
      service.links["computer"] = (channel, stop); service.wanted["computer"] = 0;
      service.views["computer"] = new("computer", "Computer", "windows", "Online", null, [], []);
      var inbox = (Channel<JsonElement>)typeof(ComputerChannel).GetField("inbox", System.Reflection.BindingFlags.Instance | System.Reflection.BindingFlags.NonPublic)!.GetValue(channel)!;
      inbox.Writer.TryWrite(JsonSerializer.SerializeToElement(new { t = "error", code = "unauthenticated", message = "Approval was withdrawn. Approve this computer again." }));
      await service.ReadAsync("computer", channel, stop);
      Assert.False(service.wanted.ContainsKey("computer"));
      Assert.False(service.retrying.ContainsKey("computer"));
      Assert.Contains("Approval was withdrawn", service.views["computer"].Note);
    }
    internal static async Task ProveReplyIdentityAsync()
    {
      await using var service = ScratchService();
      var one = new TaskCompletionSource<JsonElement>(); var two = new TaskCompletionSource<JsonElement>();
      service.pending[("one", "same-request")] = ("rid", ["reply"], one);
      service.pending[("two", "same-request")] = ("rid", ["reply"], two);
      service.CompleteRequest("one", JsonSerializer.SerializeToElement(new { t = "error", rid = "same-request", message = "Refused by one" }));
      Assert.True(one.Task.IsFaulted); Assert.False(two.Task.IsCompleted);
    }
  }
}
