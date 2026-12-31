using System.Collections.Concurrent;
using System.Text.Json;
using TerminalDeck.Core.Remote;
using TerminalDeck.Core.Sessions;

namespace TerminalDeck.Core.Tests.Remote;

public sealed partial class PhoneHostFeaturesTests
{
  [Fact]
  public async Task W31Lk_attach_and_output_use_relay_with_no_direct_route_even_after_its_deadline()
  {
    using var identity = NoiseIdentity.Generate(); var (trust, credential, phone) = LinkKit.Approved();
    using var phoneIdentity = phone;
    var host = new Host(); const string id = "11111111-1111-4111-8111-111111111111";
    host.Terminal.Add(Session(id, "shell", SessionState.Running));
    var screens = new PhoneScreens(new Screen(), () => true, "off", () => [], (_, _, _, _, _) => ValueTask.FromResult("Sent."));
    using var app = new PhoneHostFeatures(new PhoneLink(trust, "Fixture PC", "0.1", new NoSessions()), trust, host, new Activity(), screens);
    var net = new MemoryNet { NeverConnect = true };
    var setup = new LinkSetup(new MemoryEngine(net), (_, _) => ValueTask.FromResult(new LinkServers([], "all")))
      { Eligible = LinkEligibility.For(trust), ReleaseAfter = TimeSpan.Zero };
    await using var connection = new RelayHostConnection(identity, app, linkSetup: setup);
    var relay = new SimRelay(1);
    var client = new LinkClient((_, events) => net.Make(events, false), phone, relay, false, false)
      { Only = true, Keep = true, Prove = true };
    var received = new ConcurrentQueue<(JsonElement Frame, bool Direct)>();
    client.Other = (frame, direct, _) => received.Enqueue((frame, direct));
    relay.ToClient = new Pipe(1, client.FromRelay);
    using var stop = new CancellationTokenSource();
    var running = connection.RunAsync(relay.HostSocket, stop.Token, keepLinks: true);
    try
    {
      await client.OpenAsync(identity.PublicKey);
      await client.SendAsync(LinkKit.Hello(credential, link: true, only: true, keep: true, prove: true));
      await client.WaitAsync(() => client.Welcome is not null, 3000); Assert.NotNull(client.Welcome);
      var caps = client.Welcome.Value.GetProperty("capabilities").EnumerateArray().Select(c => c.GetString()).ToArray();
      Assert.Contains("link.prove", caps); Assert.DoesNotContain("link.only", caps);
      async Task Attach(int count)
      {
        await client.SendAsync(JsonSerializer.SerializeToUtf8Bytes(new { t = "attach", id, cols = 80, rows = 24 }));
        await client.WaitAsync(() => received.Count(r => r.Frame.GetProperty("t").GetString() == "output") >= count, 3000);
        Assert.Equal(count, received.Count(r => r.Frame.GetProperty("t").GetString() == "output"));
      }
      await Attach(1);
      Assert.Equal(new[] { "attached", "output", "status" }, received.Select(r => r.Frame.GetProperty("t").GetString()));
      Assert.All(received, r => Assert.False(r.Direct));
      Assert.Null(connection.LinkRoute(Convert.ToHexStringLower(client.ChannelId)));
      // A kept relay-mode client intentionally consumes `end` without EndFromHost. Its second offer proves the
      // failed first attempt and its deadline completed without ending the sealed session.
      await client.WaitAsync(() => client.Offers >= 2 || client.Closed, 15_000);
      Assert.True(client.Offers >= 2); Assert.False(client.Closed);
      await Attach(2);
      Assert.All(received.Where(r => r.Frame.GetProperty("t").GetString() == "output"), r =>
      { Assert.False(r.Direct); Assert.Equal("PS C:\\Work\\Sample> ", r.Frame.GetProperty("data").GetString()); });
      Assert.Null(connection.LinkRoute(Convert.ToHexStringLower(client.ChannelId)));
    }
    finally
    {
      client.Close(); await stop.CancelAsync();
      try { await running; } catch (OperationCanceledException) { }
    }
  }
}
