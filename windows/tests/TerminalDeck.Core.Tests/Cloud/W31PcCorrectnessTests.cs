using System.Security.Cryptography;
using System.Threading.Channels;
using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class W31PcCorrectnessTests
{
  private const string Subject = CloudFakeService.Subject;
  private const string Device = "e3c75f30-363e-4323-a592-cf07fe14c4a6";
  private const string Other = "8acf76f0-cb57-4f6e-b2fb-cef16fa3697e";
  private sealed class Slot : ICloudTrustSlot, ICloudLedgerSlot
  {
    public byte[]? Bytes;
    public byte[]? Read() => Bytes?.ToArray();
    public void Write(byte[] bytes) => Bytes = bytes.ToArray();
  }
  private sealed class Feed(IReadOnlyList<CloudFeedEntry> entries) : ICloudFeed
  {
    public Task<IReadOnlyList<CloudFeedEntry>> ChangesAsync(ulong after, int limit, CancellationToken ct) =>
      Task.FromResult<IReadOnlyList<CloudFeedEntry>>(entries.Where(e => e.Seq > after).Take(limit).ToArray());
  }
  private sealed class Sink : ICloudPackSink
  {
    public string? Failure;
    public List<ulong> Tried { get; } = [];
    public List<(ulong Seq, bool Late)> Applied { get; } = [];
    public Task ApplyAsync(CloudFeedEntry entry, CloudSegmentDescriptor descriptor, string signer, bool late, CancellationToken ct)
    {
      Tried.Add(entry.Seq);
      if (entry.Seq == 1 && Failure is { } code) throw new CloudFailure(code);
      Applied.Add((entry.Seq, late));
      return Task.CompletedTask;
    }
  }
  private static CloudTrustStore Trust(Slot? slot = null, Func<long>? now = null) =>
    new(CloudWire.Issuer, Subject, slot ?? new Slot(), () => false, now ?? (() => 110));
  private static void Press(CloudTrustStore trust, CloudDeviceRegistration registration) =>
    trust.Trust([CloudTrustCapture.Shown(registration.DeviceId, "Fixture", registration.SignPublicJwk)!], false, null);
  private static CloudTrustStore.HistoricalRegistration Retired(CloudDeviceRegistration registration) =>
    new(registration.DeviceId, registration.SignPublicJwk, "revoked", RegisteredAt: 100, RemovedAt: 200);
  private static CloudFeedEntry Pack(ulong sequence, CloudDeviceKeys keys, string domain, long at = 150)
  {
    var unsigned = new CloudSegmentDescriptor(CloudBytes.NewTransportId(), CloudBytes.NewTransportId(), "brain", "brain", [domain], 1,
      Convert.ToHexStringLower(RandomNumberGenerator.GetBytes(32)), 100, 1, "td-ops-1", "");
    return new(sequence, "brain", keys.Registration("Fixture", "1").DeviceId,
      unsigned with { Signature = CloudBytes.Base64Url(keys.Sign(unsigned.SigningBytes(Subject))) }, CreatedAt: at);
  }

  [Theory]
  [InlineData(99, false)] [InlineData(100, true)] [InlineData(199, true)] [InlineData(200, false)] [InlineData(201, false)]
  public void Retired_device_authority_is_bounded_by_registration_and_removal(long at, bool allowed)
  {
    var keys = CloudDeviceKeys.Fresh(); var registration = keys.Registration("Fixture", "1"); var trust = Trust();
    trust.RememberHistoricalDevices([Retired(registration)]);
    Assert.Null(trust.TrustedSigningKey(registration.DeviceId));
    Assert.Equal(allowed, Assert.IsType<CloudHistoricalDeviceKey>(trust.HistoricalSigningKey(registration.DeviceId)).Permits(at));
    var judged = new CloudJudgedFeed(Subject, "brain", new Feed([]), new Sink(), trust, new CloudFeedLedger(new Slot()));
    Assert.Equal(allowed, judged.Judge(Pack(1, keys, "notes", at)) is CloudPackVerdict.Apply);
  }

  [Fact]
  public void Later_explicit_withdrawal_tightens_history_without_restoring_current_trust()
  {
    var at = 110L; var keys = CloudDeviceKeys.Fresh(); var registration = keys.Registration("Fixture", "1"); var trust = Trust(now: () => at);
    Press(trust, registration);
    trust.RememberHistoricalDevices([Retired(registration)]);
    at = 150; trust.StopTrusting(registration.DeviceId);
    var history = Assert.IsType<CloudHistoricalDeviceKey>(trust.HistoricalSigningKey(registration.DeviceId));
    Assert.True(history.Permits(149)); Assert.False(history.Permits(150)); Assert.False(history.Permits(175));
    Assert.Null(trust.TrustedSigningKey(registration.DeviceId));
    trust.RememberHistoricalDevices([Retired(registration)]);
    Assert.Equal(150, trust.HistoricalSigningKey(registration.DeviceId)!.StoppedAt);
  }

  [Fact]
  public void Changed_or_ambiguous_historical_keys_never_supply_authority()
  {
    var first = CloudDeviceKeys.Fresh().Registration("Fixture", "1");
    var changed = CloudDeviceKeys.Fresh().Registration("Fixture", "1");
    var trust = Trust(); Press(trust, first);
    trust.RememberHistoricalDevices([Retired(first) with { SignPublicJwk = changed.SignPublicJwk }]);
    Assert.Null(trust.HistoricalSigningKey(first.DeviceId));
    trust = Trust();
    trust.RememberHistoricalDevices([Retired(first), Retired(first)]);
    Assert.Null(trust.HistoricalSigningKey(first.DeviceId));
    trust.RememberHistoricalDevices([Retired(first), Retired(first) with { DeviceId = Other }]);
    Assert.Null(trust.HistoricalSigningKey(first.DeviceId)); Assert.Null(trust.HistoricalSigningKey(Other));
  }

  [Fact]
  public void Historical_authority_requires_a_known_retirement_time_and_is_cleared_on_detach()
  {
    var registration = CloudDeviceKeys.Fresh().Registration("Fixture", "1"); var trust = Trust();
    trust.RememberHistoricalDevices([Retired(registration) with { RemovedAt = null }]);
    Assert.Null(trust.HistoricalSigningKey(registration.DeviceId));
    trust.RememberHistoricalDevices([Retired(registration)]);
    Assert.False(trust.HistoricalSigningKey(registration.DeviceId)!.Permits(null));
    trust.ClearHistoricalDevices(); Assert.Null(trust.HistoricalSigningKey(registration.DeviceId));
  }

  [Theory] [InlineData("checksum_mismatch")] [InlineData("unsupported_format")] [InlineData("owner_busy")]
  public async Task Unopenable_pack_keeps_kind_order_across_restart_and_backoff_while_unrelated_kind_arrives(string reason)
  {
    var keys = CloudDeviceKeys.Fresh(); var trust = Trust(); Press(trust, keys.Registration("Fixture", "1"));
    var entries = new[] { Pack(1, keys, "notes"), Pack(2, keys, "notes"), Pack(3, keys, "tasks") };
    var slot = new Slot(); var now = 1000L; var sink = new Sink { Failure = reason };
    CloudJudgedFeed Make() => new(Subject, "brain", new Feed(entries), sink, trust, new CloudFeedLedger(slot, () => now));
    var feed = Make(); await feed.PullAsync(default);
    Assert.Equal(new[] { (3UL, false) }, sink.Applied);
    Assert.Equal(new[] { 1UL, 3UL }, sink.Tried);
    Assert.Equal(3UL, feed.Ledger.Cursor);
    Assert.Equal(new[] { 1UL, 2UL }, feed.Ledger.Deferred.Select(d => d.Seq));
    Assert.Equal(reason == "owner_busy" ? 0 : 61_000, feed.Ledger.Deferred[0].RetryAt);
    feed = Make(); await feed.PullAsync(default);
    if (reason == "owner_busy")
    {
      // A bounded owner job wakes the collector when complete, so it can retry immediately without a timed backoff.
      Assert.Equal(new[] { 1UL, 3UL, 1UL }, sink.Tried);
      Assert.Equal(2, feed.Ledger.Deferred[0].Attempts); Assert.Equal(0, feed.Ledger.Deferred[0].RetryAt);
      sink.Failure = null; feed = Make(); await feed.PullAsync(default);
    }
    else
    {
      Assert.Equal(new[] { 1UL, 3UL }, sink.Tried);
      now = 61_000; await feed.PullAsync(default);
      Assert.Equal(2, feed.Ledger.Deferred[0].Attempts);
      Assert.Equal(181_000, feed.Ledger.Deferred[0].RetryAt);
      sink.Failure = null; feed = Make(); now = 180_999; await feed.PullAsync(default);
      Assert.Single(sink.Applied);
      now++; await feed.PullAsync(default);
    }
    Assert.Equal(new[] { (3UL, false), (1UL, true), (2UL, true) }, sink.Applied);
    Assert.Empty(feed.Ledger.Deferred);
    Assert.Equal(3UL, feed.Ledger.Cursor);
    await Make().PullAsync(default);
    Assert.Equal(3, sink.Applied.Count);
  }

  [Fact]
  public async Task Held_history_release_defers_an_unreadable_kind_and_releases_the_devices_other_kind()
  {
    var keys = CloudDeviceKeys.Fresh(); var registration = keys.Registration("Fixture", "1"); var trust = Trust();
    var entries = new[] { Pack(1, keys, "notes"), Pack(2, keys, "notes"), Pack(3, keys, "tasks") };
    var slot = new Slot(); var now = 1000L; var sink = new Sink { Failure = "checksum_mismatch" };
    var feed = new CloudJudgedFeed(Subject, "brain", new Feed(entries), sink, trust, new CloudFeedLedger(slot, () => now));
    await feed.PullAsync(default);
    Assert.Equal(3, Assert.Single(feed.Ledger.Held).Packs); Assert.Empty(sink.Tried);
    Press(trust, registration);
    await feed.ReleaseHeldAsync([registration.DeviceId], default);
    Assert.Equal(new[] { (3UL, true) }, sink.Applied);
    Assert.Empty(feed.Ledger.Held); Assert.Equal(new[] { 1UL, 2UL }, feed.Ledger.Deferred.Select(d => d.Seq));
    sink.Failure = null; now = 61_000;
    var restarted = new CloudJudgedFeed(Subject, "brain", new Feed(entries), sink, trust, new CloudFeedLedger(slot, () => now));
    await restarted.PullAsync(default);
    Assert.Equal(new[] { (3UL, true), (1UL, true), (2UL, true) }, sink.Applied);
    Assert.Empty(restarted.Ledger.Deferred); Assert.Equal(3UL, restarted.Ledger.Cursor);
  }

  [Fact]
  public void Damaged_sync_queue_is_preserved_byte_for_byte_instead_of_reset()
  {
    var folder = Path.Combine(Path.GetTempPath(), "td-w31-damaged-" + Guid.NewGuid().ToString("N"));
    var path = Path.Combine(folder, "sync", "state.json"); var damaged = "{\"v\":1,\"outbox\":[unfinished"u8.ToArray();
    try
    {
      Directory.CreateDirectory(Path.GetDirectoryName(path)!); File.WriteAllBytes(path, damaged);
      Assert.Equal("sync_state_damaged", Assert.Throws<CloudFailure>(() => CloudSyncStore.InFolder(folder, Subject)).Code);
      Assert.Equal(damaged, File.ReadAllBytes(path)); Assert.Equal(damaged, File.ReadAllBytes(path + ".damaged"));
      Assert.Throws<CloudFailure>(() => CloudSyncStore.InFolder(folder, Subject));
      Assert.Equal(damaged, File.ReadAllBytes(path + ".damaged"));
    }
    finally { if (Directory.Exists(folder)) Directory.Delete(folder, true); }
  }

  private sealed class Account(CloudTestDevice device) : ICloudSyncAccount
  {
    public CloudSnapshot Snapshot => CloudSnapshot.Dormant;
    public event Action<CloudSnapshot>? Changed { add { } remove { } }
    public bool On = true;
    public (string Subject, string DeviceId)? SyncIdentity => On ? (W31PcCorrectnessTests.Subject, device.DeviceId) : null;
    public ICloudDeviceTrust SyncTrust { get; } = new CloudTestTrust();
    public byte[] SignPack(byte[] bytes) => device.Sign(bytes);
    public Task RefreshAsync(CancellationToken ct = default) => Task.CompletedTask;
    public Task<CloudSyncCredentials> CredentialsAsync(CancellationToken ct) => device.CredentialsAsync(ct);
    public IReadOnlyDictionary<string, string> Proof(string method, string pathAndQuery, byte[] body, long timeMs, string requestId) => device.Proof(method, pathAndQuery, body, timeMs, requestId);
  }
  private sealed class NeverSockets : ICloudSyncSocketFactory
  {
    public Task<ICloudSyncSocket> ConnectAsync(Uri url, IReadOnlyDictionary<string, string> headers, CancellationToken ct) => throw new InvalidOperationException("idle engine opened a socket");
  }
  [Fact]
  public async Task Failed_setup_retries_with_bounded_delay_without_another_account_event()
  {
    var service = new CloudFakeService(); var account = new Account(new CloudTestDevice(Device, service)); var attempts = 0;
    var waits = Channel.CreateUnbounded<(TimeSpan Span, TaskCompletionSource Release)>();
    Task Delay(TimeSpan span, CancellationToken ct)
    {
      var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
      waits.Writer.TryWrite((span, release)); return release.Task.WaitAsync(ct);
    }
    var platform = new CloudSyncPlatform(_ => ++attempts < 7 ? throw new IOException("scratch setup failure") : new CloudSyncStore(new Slot(), new Slot(), Subject),
      () => service, new NeverSockets(), new CloudSyncEndpoint(CloudFakeService.Base, true), (_, _) => []);
    using var bridge = new CloudSyncBridge(account, platform, delay: Delay);
    var ready = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    bridge.StatusChanged += status => { if (status?.Phase == CloudSyncPhase.Idle) ready.TrySetResult(); };
    bridge.Start();
    foreach (var seconds in new[] { 30, 60, 120, 240, 300, 300 })
    {
      var wait = await waits.Reader.ReadAsync().AsTask().WaitAsync(TimeSpan.FromSeconds(5));
      Assert.Equal(TimeSpan.FromSeconds(seconds), wait.Span); Assert.Null(bridge.Engine); wait.Release.SetResult();
    }
    await ready.Task.WaitAsync(TimeSpan.FromSeconds(5));
    // The final retry has no record owner and therefore launches neither a timer nor a socket.
    Assert.NotNull(bridge.Engine); Assert.Equal(7, attempts); Assert.Equal(CloudSyncPhase.Idle, bridge.Status!.Phase);
  }
}
