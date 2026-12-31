using System.Text.Json;
using TerminalDeck.Core.Remote;

namespace TerminalDeck.Core.Tests.Remote;

public sealed class LinkRecoveryTests
{
  private static LinkSetup Setup(MemoryNet net) => new(new MemoryEngine(net), (_, _) => ValueTask.FromResult(new LinkServers([LinkPaths.CloudflareStun], "all"))) { ReleaseAfter = TimeSpan.Zero };
  private static Task<LinkHarness> Start(MemoryNet net, bool prove = false, bool waitMoved = true, bool respond = true) =>
    LinkHarness.StartAsync(Setup(net), (_, events) => net.Make(events, false), true, oneWayMs: 1, keep: true, prove: prove, waitMoved: waitMoved, respondToProof: respond);
  private static byte[] Echo(int n) => JsonSerializer.SerializeToUtf8Bytes(new { t = "test.echo", n });
  private static byte[] Push(int n) => JsonSerializer.SerializeToUtf8Bytes(new { t = "test.push", n });

  [Fact]
  public async Task ADeadLinkReplaysOnlyTheUnhandledTailInBothDirectionsAndReoffers()
  {
    var net = new MemoryNet(); await using var run = await Start(net);
    Assert.Contains(run.Client.Welcome!.Value.GetProperty("capabilities").EnumerateArray(), c => c.GetString() == "link.keep");
    await run.Client.SendAsync(Echo(1));
    await run.Client.WaitAsync(() => run.Client.Echoed.Contains(1), 3000);
    await run.App.Publisher!(run.ChannelHex, Push(1), CancellationToken.None);
    await run.Client.WaitAsync(() => run.Client.Pushed.Contains(1), 3000);
    var droppedHost = 0; var droppedClient = 0;
    net.DropHostControl = bytes => LinkAsk.Type(bytes) == "test.push" && Interlocked.Increment(ref droppedHost) == 1;
    net.DropClientControl = bytes => LinkAsk.Type(bytes) == "test.echo" && Interlocked.Increment(ref droppedClient) == 1;
    await run.App.Publisher(run.ChannelHex, Push(2), CancellationToken.None);
    await run.Client.SendAsync(Echo(2));
    run.Client.KillLink();
    await run.Client.SendAsync(Echo(3));
    await run.Client.WaitAsync(() => run.Client.Echoed.Contains(3) && run.Client.Pushed.Contains(2), 5000);
    Assert.False(run.Client.Closed);
    Assert.Equal([1, 2, 3], run.App.Applied());
    Assert.Equal([1, 2, 3], run.Client.Echoed);
    Assert.Equal([1, 2], run.Client.Pushed);
    Assert.Equal(1, run.Client.BacksFromHost);
    Assert.Equal(1, run.Client.HostGot);
    await run.Client.WaitAsync(() => run.Client.Offers >= 2 && run.Connection.LinkRoute(run.ChannelHex) is not null, 5000);
    Assert.True(run.Client.Offers >= 2);
    Assert.NotNull(run.Connection.LinkRoute(run.ChannelHex));
  }

  [Fact]
  public async Task AProvedInternetLinkKeepsSessionsOnTheRelayUntilBothPayloadProofsComplete()
  {
    var net = new MemoryNet { Route = "internet" };
    await using var run = await Start(net, prove: true, waitMoved: false);
    var caps = run.Client.Welcome!.Value.GetProperty("capabilities").EnumerateArray().Select(c => c.GetString()).ToArray();
    Assert.Contains("link.prove", caps); Assert.DoesNotContain("link.only", caps);
    await run.Client.SendAsync(Echo(1));
    await run.Client.WaitAsync(() => run.Client.Echoed.Contains(1), 3000);
    Assert.Equal([1], run.App.Applied()); Assert.Null(run.Connection.LinkRoute(run.ChannelHex));
    await run.Client.WaitAsync(() => run.Client.MovedAt is not null && run.Connection.LinkRoute(run.ChannelHex) is not null, 8000);
    Assert.NotNull(run.Connection.LinkRoute(run.ChannelHex));
    await run.Client.SendAsync(Echo(2));
    await run.Client.WaitAsync(() => run.Client.Echoed.Contains(2), 3000);
    Assert.Equal([1, 2], run.App.Applied());
    run.Client.KillLink();
    await run.Client.WaitAsync(() => run.Client.BacksFromHost == 1, 3000);
    // Seven-plus proof/echo messages must not inflate the app replay counter.
    Assert.Equal(1, run.Client.HostGot);
  }

  [Fact]
  public async Task AnOpenLinkThatCannotCarryPayloadsNeverTakesTheSessionOffTheRelay()
  {
    var net = new MemoryNet { Route = "internet" };
    await using var run = await Start(net, prove: true, waitMoved: false, respond: false);
    await run.Client.WaitAsync(() => run.Client.Offers >= 2, 7000);
    await run.Client.SendAsync(Echo(9));
    await run.Client.WaitAsync(() => run.Client.Echoed.Contains(9), 3000);
    Assert.Null(run.Connection.LinkRoute(run.ChannelHex));
    Assert.False(run.Client.Closed); Assert.Equal([9], run.App.Applied());
  }

  [Fact]
  public async Task PermissionWithdrawalClosesEvenANegotiatedRecoverableConnection()
  {
    var net = new MemoryNet(); await using var run = await Start(net);
    var device = run.App.Trust.List().Single().Id;
    run.Connection.EndLinksFor(device);
    await run.Client.WaitAsync(() => run.Client.Closed, 3000);
    Assert.True(run.Client.Closed); Assert.Equal(0, run.Client.BacksFromHost);
  }

  [Fact]
  public async Task AKeptLinkStillAnswersItsOwnHeartbeatWhenTheRelayIsGone()
  {
    var net = new MemoryNet(); await using var run = await Start(net);
    run.Relay.EndHostSocket(); await run.Running.WaitAsync(TimeSpan.FromSeconds(3));
    await run.Client.SendAsync("{\"t\":\"ping\"}"u8.ToArray());
    await run.Client.WaitAsync(() => run.Client.PongsViaLink > 0, 3000);
    Assert.Equal(1, run.Client.PongsViaLink);
    await run.Client.SendAsync(Echo(1));
    await run.Client.WaitAsync(() => run.Client.Echoed.Contains(1), 3000);
    Assert.Equal([1], run.App.Applied());
  }

  [Fact]
  public async Task ARelayHeartbeatOnAKeptConnectionIsAnsweredOnTheRelay()
  {
    var net = new MemoryNet(); await using var run = await Start(net);
    await run.Client.SendOnRelayAsync("{\"t\":\"ping\"}"u8.ToArray());
    await run.Client.WaitAsync(() => run.Client.PongsViaRelay > 0, 3000);
    Assert.Equal(1, run.Client.PongsViaRelay);
    Assert.Equal(0, run.Client.PongsViaLink);
  }

  [Fact]
  public void ReplayRejectsImpossibleOrEvictedCountsAndRetainsAnImmutableTail()
  {
    var replay = new LinkReplay(); var first = new byte[] { 1 };
    replay.Handed(first); first[0] = 9; replay.Handed([2]);
    Assert.Equal(new byte[] { 1 }, replay.After(0)[0]);
    Assert.Equal(new byte[] { 2 }, Assert.Single(replay.After(1)));
    Assert.Throws<ProtocolException>(() => replay.After(3));
    replay.Handed(new byte[LinkReplay.MaximumBytes]);
    Assert.Throws<ProtocolException>(() => replay.After(0));
    Assert.Single(replay.After(2));
  }

  [Fact]
  public void ProofAndKeepAreNegotiatedOnlyAlongsideTheExistingLink()
  {
    Assert.False(LinkAsk.From(LinkKit.Hello("fixture", false, keep: true, prove: true)).Keep);
    var old = LinkAsk.From(LinkKit.Hello("fixture", true));
    Assert.False(old.Keep); Assert.False(old.Prove); Assert.True(old.Only);
    var keep = LinkAsk.From(LinkKit.Hello("fixture", true, keep: true));
    Assert.True(keep.Keep); Assert.False(keep.Prove);
    var proof = LinkAsk.From(LinkKit.Hello("fixture", true, keep: true, prove: true));
    Assert.True(proof.Keep); Assert.True(proof.Prove);
  }

  private sealed class Clock : TimeProvider
  {
    public long Now;
    public override long TimestampFrequency => 1000;
    public override long GetTimestamp() => Now;
  }
  [Fact]
  public void PayloadProofNeedsSevenDistinctRoundTripsBothWaysAndThePeersAgreement()
  {
    var clock = new Clock(); var proof = new LinkPayloadProof("attempt", 0, clock);
    for (var n = 1; n <= 7; n++) {
      clock.Now = (n - 1) * 500;
      using var outbound = JsonDocument.Parse(proof.Probe(clock.Now)!);
      Assert.Equal(n, outbound.RootElement.GetProperty("seq").GetInt32());
      Assert.Equal(16384, outbound.RootElement.GetProperty("pad").GetString()!.Length);
      var inbound = JsonSerializer.SerializeToElement(new { t = "link.probe", id = "attempt", seq = n, pad = new string('x', 16384), small = true });
      Assert.NotNull(proof.Receive(inbound, clock.Now));
      proof.Receive(JsonSerializer.SerializeToElement(new { t = "link.echo", id = "attempt", seq = n, pad = new string('x', 16384) }), clock.Now);
      Assert.Equal(n == 7, proof.Prove(clock.Now));
    }
    Assert.False(proof.MayMove); proof.Peer = true; Assert.True(proof.MayMove);
    clock.Now += 4000; Assert.True(proof.Expired(clock.Now));
  }
  [Fact]
  public void WrongAttemptAndRepeatedEchoesCannotKeepAStalledLinkAlive()
  {
    var clock = new Clock(); var proof = new LinkPayloadProof("current", 0, clock);
    proof.Probe(0);
    var echo = JsonSerializer.SerializeToElement(new { t = "link.echo", id = "current", seq = 1, pad = "" });
    clock.Now = 100; proof.Receive(echo, clock.Now);
    clock.Now = 4000; proof.Receive(echo, clock.Now);
    proof.Receive(JsonSerializer.SerializeToElement(new { t = "link.echo", id = "old", seq = 1, pad = "" }), clock.Now);
    clock.Now = 4100; Assert.True(proof.Expired(clock.Now)); Assert.False(proof.Local);
  }
}
