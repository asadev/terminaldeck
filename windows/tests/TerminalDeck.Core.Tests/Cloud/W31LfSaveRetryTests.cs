using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class W31LfSaveRetryTests
{
  private sealed class Source(string source = "servers", string domain = CloudSecretsDomains.Server) : ICloudSecretsStore, ICloudSecretsChangeTrackedStore
  {
    public string SourceId => source; public string Domain => domain; public string InventoryRow => "I14";
    public int Calls, Fails = int.MaxValue, MarkFails; public string Mark = "one"; public string Code = "secrets_locked";
    public Task<string?> ChangeMarkAsync() => MarkFails-- > 0 ? throw new CloudFailure("secrets_locked") : Task.FromResult<string?>(Mark);
    public Task<IReadOnlyList<CloudSecretRecord>> CaptureAsync()
    {
      Calls++;
      if (Fails-- > 0) throw new CloudFailure(Code, retryable: Code == "transient");
      return Task.FromResult<IReadOnlyList<CloudSecretRecord>>([new(SourceId, "fixture", Domain, CloudJson.Obj(("password", CloudJson.From("fixture-value"))))]);
    }
    public Task ValidateAsync(CloudSecretRecord record) => Task.CompletedTask;
    public Task<CloudApplyStatus> MergeAsync(CloudSecretRecord record) => Task.FromResult(CloudApplyStatus.AlreadyPresent);
    public Task<bool> VerifyAsync(CloudSecretRecord record, CloudApplyStatus outcome) => Task.FromResult(true);
  }
  private static async Task<CloudSecretsLogicalAdapter> Adapter(Source source, List<string> log, Func<long> clock)
  {
    var service = new CloudSecretsFakeService(); var device = new CloudSecretsTestDevice(service, "Fixture PC");
    await device.Handover.SetupSilentlyAsync();
    return new(source, new(CloudFakeService.Subject, device.Id, device.Handover), device.Id, null, () => "queue", _ => true, log: log.Add, monotonicNow: clock);
  }

  [Theory]
  [InlineData("secrets_locked")]
  [InlineData("unavailable")]
  [InlineData("gate_closed")]
  [InlineData("transient")]
  public async Task An_available_source_gets_one_short_hand_back_retry(string code)
  {
    var source = new Source { Fails = 1, Code = code }; var log = new List<string>();
    using var adapter = await Adapter(source, log, () => 100);
    var capture = await adapter.CaptureAsync(() => 1_800_000_000_000, default);
    Assert.Single(capture.Operations); Assert.Equal(2, source.Calls); capture.Commit();
    Assert.Contains("works again", Assert.Single(log));
  }

  [Fact]
  public async Task A_busy_change_mark_is_also_a_source_failure_and_recovers_without_holding_other_sources()
  {
    var source = new Source { MarkFails = 1, Fails = 0 }; var log = new List<string>();
    using var adapter = await Adapter(source, log, () => 100);
    Assert.Single((await adapter.CaptureAsync(() => 1_800_000_000_000, default)).Operations);
    Assert.Equal(1, source.Calls); Assert.Contains("works again", Assert.Single(log)); Assert.Null(adapter.SaveRetryDelay);
  }

  [Fact]
  public async Task Passing_failures_keep_their_place_at_the_capped_delay_and_clear_on_change_or_detach()
  {
    long tick = 100; var source = new Source(); var log = new List<string>();
    using var adapter = await Adapter(source, log, () => tick);
    await adapter.CaptureAsync(() => 1_800_000_000_000, default);
    Assert.Equal(2, source.Calls);
    foreach (var wait in new long[] { 30_000, 60_000, 120_000, 240_000 })
    {
      var before = source.Calls;
      tick += wait - 1; await adapter.CaptureAsync(() => 1_800_000_000_000, default); Assert.Equal(before, source.Calls);
      tick++; await adapter.CaptureAsync(() => 1_800_000_000_000, default); Assert.Equal(before + 1, source.Calls);
    }
    Assert.Contains("did not finish in 6 tries", Assert.Single(log));
    Assert.Equal(TimeSpan.FromMinutes(4), adapter.SaveRetryDelay);
    tick += 300_000; await adapter.CaptureAsync(() => 1_800_000_000_000, default); Assert.Equal(7, source.Calls); Assert.Single(log);
    source.Mark = "two"; source.Fails = 0;
    Assert.Single((await adapter.CaptureAsync(() => 1_800_000_000_000, default)).Operations);
    Assert.Equal(2, log.Count); Assert.Contains("works again", log[1]);
    adapter.Dispose(); var calls = source.Calls;
    Assert.Empty((await adapter.CaptureAsync(() => 1, default)).Operations); Assert.Equal(calls, source.Calls);
  }

  [Fact]
  public async Task A_passing_failure_after_a_nonpassing_failure_rearms_the_existing_wake()
  {
    long tick = 100; var source = new Source { Code = "unsupported_format" }; var log = new List<string>();
    using var adapter = await Adapter(source, log, () => tick);
    await adapter.CaptureAsync(() => 1_800_000_000_000, default);
    Assert.Null(adapter.SaveRetryDelay);
    source.Code = "unavailable";
    await adapter.CaptureAsync(() => 1_800_000_000_000, default);
    Assert.Equal(TimeSpan.FromSeconds(30), adapter.SaveRetryDelay);
    for (var i = 0; i < 8; i++)
    {
      tick += (long)adapter.SaveRetryDelay!.Value.TotalMilliseconds;
      await adapter.CaptureAsync(() => 1_800_000_000_000, default);
      Assert.NotNull(adapter.SaveRetryDelay);
    }
    source.Fails = 0; tick += 240_000;
    Assert.Single((await adapter.CaptureAsync(() => 1_800_000_000_000, default)).Operations);
    Assert.Null(adapter.SaveRetryDelay); Assert.Contains(log, line => line.Contains("works again"));
  }

  [Fact]
  public async Task Another_secret_source_continues_during_the_hand_back_and_the_existing_bridge_gets_the_short_due_time()
  {
    var service = new CloudFakeService(); var keyService = new CloudSecretsFakeService();
    var device = new CloudSecretsTestDevice(keyService, "Fixture PC"); await device.Handover.SetupSilentlyAsync();
    var signing = new CloudTestDevice(device.Id, service); var trust = new CloudTestTrust(); trust.Trusted[device.Id] = signing.Jwk;
    var content = new CloudSecretsContent(CloudFakeService.Subject, device.Id, device.Handover);
    var source = new Source(); var other = new Source("mcp-user", CloudSecretsDomains.Mcp) { Fails = 0 };
    var store = new CloudSyncStore(new CloudMemorySlot(), new CloudMemorySlot(), CloudFakeService.Subject);
    var bad = new CloudSecretsLogicalAdapter(source, content, device.Id, null, store.OutboxId, _ => true, monotonicNow: () => 100);
    var good = new CloudSecretsLogicalAdapter(other, content, device.Id, null, store.OutboxId, _ => true, monotonicNow: () => 100);
    var client = new CloudFeedClient(new(CloudFakeService.Base, test: true), CloudFakeService.Subject, signing, service, store, () => service.Now);
    var engine = new CloudSyncEngine(CloudFakeService.Subject, device.Id, client, store, trust, signing.Sign, [],
      now: () => service.Now, secrets: new(content, [bad, good], new CloudMemorySlot()));
    try
    {
      await engine.CaptureAsync(default);
      Assert.Equal(1, other.Calls); Assert.Single(store.Outbox);
      await engine.PendingOwnerWork;
      Assert.Equal(2, source.Calls); Assert.Equal(TimeSpan.FromSeconds(30), engine.NextSecretSaveDelay);
      await engine.CaptureAsync(default); Assert.Equal(2, source.Calls);
      engine.Forget(); Assert.Null(engine.NextSecretSaveDelay);
    }
    finally { engine.Forget(); }
  }
}
