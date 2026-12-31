using System.Text.Json;
using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class W31PcAccountTests
{
  private sealed class Slot : ICloudSecretStore
  {
    private byte[]? value;
    public bool Exists => value is not null;
    public byte[]? Read() => value?.ToArray();
    public void Write(ReadOnlySpan<byte> bytes) => value = bytes.ToArray();
    public void Remove() => value = null;
  }
  private sealed class Clock(int hours) : TimeProvider
  {
    public override DateTimeOffset GetUtcNow() => DateTimeOffset.UtcNow.AddHours(hours);
  }
  private sealed class Http(bool free = false) : ICloudHttp
  {
    public CloudServiceFake Service { get; } = new();
    public int StateReads;
    public bool Offline;
    public readonly List<(string Device, long SignedAt)> LeaveNotes = [];
    public Task<CloudHttpResponse> SendAsync(CloudHttpRequest request, CancellationToken ct)
    {
      if (Offline) throw new HttpRequestException("fixture network unavailable");
      if (request.Url.AbsolutePath == "/v1/subscription")
        return Task.FromResult(new CloudHttpResponse(200, JsonSerializer.SerializeToUtf8Bytes(new CloudSubscription(free ? "on" : "off", "none", Tier: free ? "free" : "paid"), CloudWire.Json)));
      if (request.Url.AbsolutePath == "/v1/state") StateReads++;
      if (request.Url.AbsolutePath == "/v1/devices/leave")
      {
        Assert.DoesNotContain("Authorization", request.Headers.Keys);
        using var note = JsonDocument.Parse(request.Body);
        Assert.Equal(CloudServiceFake.UserId, note.RootElement.GetProperty("sub").GetString());
        Assert.Equal(new[] { "deviceId", "signature", "signedAt", "sub" }, note.RootElement.EnumerateObject().Select(p => p.Name).Order(StringComparer.Ordinal));
        var signedAt = note.RootElement.GetProperty("signedAt").GetString()!;
        Assert.Equal(13, signedAt.Length);
        var time = long.Parse(signedAt, System.Globalization.CultureInfo.InvariantCulture);
        Assert.InRange(time, 1, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() + 60_000);
        var device = note.RootElement.GetProperty("deviceId").GetString()!;
        LeaveNotes.Add((device, time)); Service.Removed.Add(device);
        return Task.FromResult(new CloudHttpResponse(200, "{}"u8.ToArray()));
      }
      if (free && request.Url.AbsolutePath == "/v1/devices/remove")
      {
        using var body = JsonDocument.Parse(request.Body);
        Assert.Equal("0", body.RootElement.GetProperty("expectedVaultVersion").GetString());
        return Task.FromResult(new CloudHttpResponse(200, JsonSerializer.SerializeToUtf8Bytes(new { deviceId = body.RootElement.GetProperty("deviceId").GetString(), status = "revoked" })));
      }
      return Service.SendAsync(request, ct);
    }
  }
  private static CloudAccountClient Account(Slot slot, Http http, TimeProvider? clock = null) =>
    new(CloudConfiguration.Today("PC", "1"), slot, http, new CountingRandom(), new FakeBrowser(), clock);
  private static Uri Back(Uri start)
  {
    var q = start.Query.TrimStart('?').Split('&').Select(s => s.Split('=', 2)).ToDictionary(s => s[0], s => Uri.UnescapeDataString(s[1]));
    return new Uri($"terminaldeck://cloud/return/{q["callback"]}?code=Q29kZUZyb21UaGVXZWJzaXRlX19fX19fX19fX19fX19&state={q["state"]}");
  }
  [Fact] public async Task Free_account_removes_another_device_without_reading_storage_state()
  {
    var http = new Http(true);
    using var account = Account(new Slot(), http);
    await account.FinishAppReturnAsync(Back(await account.BeginSignInAsync()));
    var other = account.Snapshot.DeviceRows.Single(r => !r.ThisDevice).DeviceId;
    await account.SignOutDeviceAsync(other);
    Assert.DoesNotContain(account.Snapshot.DeviceRows, r => r.DeviceId == other);
    Assert.Equal(0, http.StateReads);
  }
  [Theory] [InlineData(-72)] [InlineData(72)]
  public async Task Fresh_service_session_is_valid_with_wrong_local_clock(int hours)
  {
    var http = new Http();
    using var account = Account(new Slot(), http, new Clock(hours));
    Assert.True(await account.FinishAppReturnAsync(Back(await account.BeginSignInAsync())));
    Assert.Equal(CloudPhase.SignedIn, account.Snapshot.Phase);
    var proof = http.Service.Requests.Last(r => r.Headers.ContainsKey("X-TD-Time"));
    Assert.InRange(Math.Abs(long.Parse(proof.Headers["X-TD-Time"]) - DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()), 0, 30_000);
  }
  [Fact] public async Task Pending_browser_return_survives_a_new_account_instance_and_is_consumed_once()
  {
    var slot = new Slot(); var http = new Http();
    using var first = Account(slot, http);
    var back = Back(await first.BeginSignInAsync());
    using var second = Account(slot, http);
    await second.ResumeAsync();
    Assert.True(await second.FinishAppReturnAsync(back));
    Assert.Equal(CloudPhase.SignedIn, second.Snapshot.Phase);
    Assert.False(await second.FinishAppReturnAsync(back));
  }
  [Fact] public async Task Failed_local_signout_removal_is_retried_after_restart()
  {
    var slot = new Slot(); var http = new Http();
    using var first = Account(slot, http);
    await first.FinishAppReturnAsync(Back(await first.BeginSignInAsync()));
    var device = first.Snapshot.ThisDeviceId;
    http.Service.RemoveFails = true;
    await first.SignOutAsync();
    Assert.Equal(CloudPhase.SignedOut, first.Snapshot.Phase);
    http.Service.RemoveFails = false;
    using var second = Account(slot, http);
    await second.ResumeAsync();
    Assert.Contains(device, http.Service.Removed);
    Assert.Null(second.ReachIdentity);
    Assert.False(slot.Exists);
  }

  [Fact] public async Task Offline_signout_after_restart_with_a_future_PC_clock_retains_only_a_nonfuture_leave_note()
  {
    var slot = new Slot(); var http = new Http(); string device; long issuedAt;
    using (var first = Account(slot, http))
    {
      await first.FinishAppReturnAsync(Back(await first.BeginSignInAsync()));
      device = first.Snapshot.ThisDeviceId!;
      using var saved = JsonDocument.Parse(slot.Read()!);
      var token = saved.RootElement.GetProperty("session").GetProperty("accessToken").GetString()!;
      using var claims = JsonDocument.Parse(CloudWire.FromBase64Url(token.Split('.')[1])!);
      issuedAt = checked((long)(claims.RootElement.GetProperty("iat").GetDouble() * 1000));
    }
    var otherDevices = http.Service.Others.Select(row => row.Device.DeviceId).ToArray();
    http.Service.RemoveFails = true; http.Offline = true;
    using (var wrongClock = Account(slot, http, new Clock(72)))
    {
      // Load the existing session at sign-out, without first teaching this new instance the service's clock.
      await wrongClock.SignOutAsync();
      Assert.Equal(CloudPhase.SignedOut, wrongClock.Snapshot.Phase); Assert.Null(wrongClock.ReachIdentity);
    }
    Assert.Empty(http.Service.Removed);
    using (var retained = JsonDocument.Parse(slot.Read()!))
    {
      Assert.Equal(new[] { "leaveNotes", "signedOut" }, retained.RootElement.EnumerateObject().Select(p => p.Name).Order(StringComparer.Ordinal));
      Assert.True(retained.RootElement.GetProperty("signedOut").GetBoolean());
      var note = Assert.Single(retained.RootElement.GetProperty("leaveNotes").EnumerateArray());
      Assert.Equal(new[] { "deviceId", "signature", "signedAt", "sub" }, note.EnumerateObject().Select(p => p.Name).Order(StringComparer.Ordinal));
      Assert.Equal(device, note.GetProperty("deviceId").GetString());
      Assert.Equal(issuedAt, long.Parse(note.GetProperty("signedAt").GetString()!, System.Globalization.CultureInfo.InvariantCulture));
      Assert.InRange(issuedAt, 1, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
      // Exact field whitelists above exclude the session, access/refresh tokens, and signing/wrapping keys.
    }
    http.Offline = false; http.Service.RemoveFails = false;
    using var retry = Account(slot, http, new Clock(72));
    await retry.ResumeAsync();
    Assert.Equal(new[] { (device, issuedAt) }, http.LeaveNotes);
    Assert.Equal(new[] { device }, http.Service.Removed);
    Assert.All(otherDevices, other => Assert.DoesNotContain(other, http.Service.Removed));
    Assert.False(slot.Exists); Assert.Null(retry.ReachIdentity);
  }

  private sealed class SecretsSlots : ICloudSecretsSlots
  {
    public Dictionary<string, byte[]> Values { get; } = new(StringComparer.Ordinal);
    public int Removals;
    public byte[]? Read(string name) => Values.TryGetValue(name, out var bytes) ? bytes.ToArray() : null;
    public void Write(string name, byte[] bytes) => Values[name] = bytes.ToArray();
    public void Remove(string name) => Values.Remove(name);
    public void RemoveAll() { Removals++; Values.Clear(); }
  }
  private sealed class NoSockets : ICloudSyncSocketFactory
  {
    public Task<ICloudSyncSocket> ConnectAsync(Uri url, IReadOnlyDictionary<string, string> headers, CancellationToken ct) =>
      throw new InvalidOperationException("Cloud is off; no socket should open");
  }

  [Fact] public async Task Authenticated_remote_signout_erases_only_this_devices_key_slots_even_when_Cloud_was_off_before_bridge_start()
  {
    var http = new Http(); var saved = new Slot();
    using var account = Account(saved, http);
    await account.FinishAppReturnAsync(Back(await account.BeginSignInAsync()));
    var device = account.Snapshot.ThisDeviceId!;
    await account.SetUseCloudAsync(false);
    Assert.Equal(CloudPhase.Paused, account.Snapshot.Phase);
    var own = new SecretsSlots(); var other = new SecretsSlots();
    foreach (var name in new[] { "key", "archive-1", "seen", "book" })
    { own.Write(name, [1, 2, 3]); other.Write(name, [4, 5, 6]); }
    var requestedSlots = new List<(string Subject, string Device)>();
    var platform = new CloudSyncPlatform(_ => throw new InvalidOperationException("Cloud off built a sync store"),
      () => throw new InvalidOperationException("Cloud off built sync HTTP"), new NoSockets(), new CloudSyncEndpoint(CloudFakeService.Base, true),
      (_, _) => throw new InvalidOperationException("Cloud off built record owners"),
      Secrets: new CloudSecretsPlatform((subject, id) =>
      {
        requestedSlots.Add((subject, id));
        return id == device ? own : other;
      }, _ => throw new InvalidOperationException("Cloud off built a secrets folder")));
    using var bridge = new CloudSyncBridge(account, platform); bridge.Start();
    Assert.Null(bridge.Engine); Assert.Null(bridge.Status); Assert.Empty(requestedSlots);
    http.Service.RefuseDevicesWith = "device_revoked";
    Assert.Equal("device_revoked", (await Assert.ThrowsAsync<CloudFailure>(() => account.RefreshAsync())).Code);
    Assert.Equal(CloudPhase.SignedOut, account.Snapshot.Phase);
    Assert.Equal(new[] { (CloudServiceFake.UserId, device) }, requestedSlots);
    Assert.Equal(1, own.Removals); Assert.Empty(own.Values);
    Assert.Equal(0, other.Removals); Assert.Equal(4, other.Values.Count);
    Assert.Null(bridge.Engine); Assert.Null(bridge.Status);
  }

  [Fact] public async Task A_transient_device_list_failure_with_Cloud_off_keeps_all_password_key_slots()
  {
    var http = new Http();
    using var account = Account(new Slot(), http);
    await account.FinishAppReturnAsync(Back(await account.BeginSignInAsync()));
    await account.SetUseCloudAsync(false);
    var own = new SecretsSlots(); own.Write("key", [1, 2, 3]);
    var platform = new CloudSyncPlatform(_ => throw new InvalidOperationException(), () => throw new InvalidOperationException(),
      new NoSockets(), new CloudSyncEndpoint(CloudFakeService.Base, true), (_, _) => [],
      Secrets: new CloudSecretsPlatform((_, _) => own, _ => throw new InvalidOperationException()));
    using var bridge = new CloudSyncBridge(account, platform); bridge.Start();
    http.Service.RefuseDevicesWith = "unavailable";
    await account.RefreshAsync();
    Assert.Equal(0, own.Removals); Assert.Equal(new byte[] { 1, 2, 3 }, own.Read("key"));
    Assert.NotEqual(CloudPhase.SignedOut, account.Snapshot.Phase);
  }
}
