using TerminalDeck.Core.Remote;

namespace TerminalDeck.Core.Tests.Remote;

public sealed class ReachWithdrawalRetryTests
{
  private sealed class Service : IReachAccountService
  {
    public int Withdrawals;
    public bool Published;
    public string? Account = "fixture-account";
    public string Device = ReachAccountTests.MacId;
    public bool FailFirst = true;
    public bool CancelFirst;
    public Func<Task>? BeforePublish;
    public Func<Task>? BeforeWithdraw;
    public List<(string? Account, string Device)> Withdrawn { get; } = [];
    public string? SignedInAccount() => Account;
    public string? MachineDeviceId() => Device;
    public Task<bool> ReachEntitledAsync(CancellationToken ct = default) => Task.FromResult(true);
    public Task<ReachRoster> RosterAsync(CancellationToken ct = default) => Task.FromResult(new ReachRoster("fixture-account", "1", ReachPolicy.AccountOnly, []));
    public Task<ReachRelayToken> RelayTokenAsync(CancellationToken ct = default) => Task.FromResult(new ReachRelayToken("fixture", DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() + 900_000));
    public async Task PublishAsync(ReachPresenceRecord presence, CancellationToken ct = default)
    { if (BeforePublish is { } wait) await wait(); Published = true; }
    public async Task WithdrawAsync(string deviceId, CancellationToken ct = default)
    {
      Withdrawals++; Withdrawn.Add((Account, deviceId));
      if (Withdrawals == 1 && CancelFirst) throw new OperationCanceledException();
      if (Withdrawals == 1 && FailFirst) throw new IOException("Synthetic service unavailable");
      if (BeforeWithdraw is { } wait) await wait(); Published = false;
    }
    public Task RemoveDeviceAsync(string id, CancellationToken ct = default) => Task.CompletedTask;
  }
  [Theory]
  [InlineData(false)]
  [InlineData(true)]
  public async Task DisabledRestartRetriesTheSavedAccountAndDeviceUntilAcknowledged(bool cancel)
  {
    var folder = Path.Combine(Path.GetTempPath(), "td-withdraw-restart-" + Guid.NewGuid().ToString("N"));
    try
    {
      var service = new Service { CancelFirst = cancel }; var gate = new ReachAccountGate(folder, service, _ => { });
      ReachPresence Presence(ReachAccountGate g) => new(g, service, new ReachAccountTests.FakeRelay(), () => new("fixture-host", "fixture-key", "Test PC"));
      gate.SetEnabled(true); await Presence(gate).SyncAsync(); gate.SetEnabled(false); await Presence(gate).SyncAsync(); Assert.Equal(1, service.Withdrawals);
      var restarted = new ReachAccountGate(folder, service, _ => { }); Assert.False(restarted.Settings().Enabled);
      var presence = Presence(restarted); await presence.SyncAsync(); Assert.Equal(2, service.Withdrawals); Assert.False(service.Published);
      await presence.SyncAsync(); Assert.Equal(2, service.Withdrawals);
    }
    finally { if (Directory.Exists(folder)) Directory.Delete(folder, true); }
  }
  [Fact]
  public async Task OffPressIsDurableEvenIfTheProcessEndsBeforeItsFirstWithdrawal()
  {
    var folder = Path.Combine(Path.GetTempPath(), "td-withdraw-press-" + Guid.NewGuid().ToString("N"));
    try
    {
      var service = new Service { FailFirst = false, Published = true }; var gate = new ReachAccountGate(folder, service, _ => { });
      gate.SetEnabled(false);
      var restarted = new ReachAccountGate(folder, service, _ => { });
      await new ReachPresence(restarted, service, new ReachAccountTests.FakeRelay(), () => null).SyncAsync();
      Assert.Single(service.Withdrawn); Assert.False(service.Published);
    }
    finally { if (Directory.Exists(folder)) Directory.Delete(folder, true); }
  }
  [Fact]
  public async Task EnablingAgainSupersedesAFailedWithdrawalAndNeverWithdrawsTheNewPublication()
  {
    var folder = Path.Combine(Path.GetTempPath(), "td-withdraw-enable-" + Guid.NewGuid().ToString("N"));
    try
    {
      var service = new Service(); var gate = new ReachAccountGate(folder, service, _ => { });
      var presence = new ReachPresence(gate, service, new ReachAccountTests.FakeRelay(), () => new("fixture-host", "fixture-key", "Test PC"));
      gate.SetEnabled(true); await presence.SyncAsync(); gate.SetEnabled(false); await presence.SyncAsync();
      gate.SetEnabled(true); Assert.Equal(ReachPresenceStatus.Published, await presence.SyncAsync()); await presence.SyncAsync();
      Assert.Equal(1, service.Withdrawals); Assert.True(service.Published);
    }
    finally { if (Directory.Exists(folder)) Directory.Delete(folder, true); }
  }
  [Fact]
  public async Task OldAccountWithdrawalWaitsForItsOwnAccountAndCannotWithdrawTheNewAccount()
  {
    var folder = Path.Combine(Path.GetTempPath(), "td-withdraw-account-" + Guid.NewGuid().ToString("N"));
    try
    {
      var service = new Service(); var gate = new ReachAccountGate(folder, service, _ => { });
      var presence = new ReachPresence(gate, service, new ReachAccountTests.FakeRelay(), () => new("fixture-host", "fixture-key", "Test PC"));
      gate.SetEnabled(true); await presence.SyncAsync(); gate.SetEnabled(false); await presence.SyncAsync();
      service.Account = "second-fixture-account"; service.Device = ReachAccountTests.OtherId;
      await presence.SyncAsync(); Assert.Equal(1, service.Withdrawals);
      gate.SetEnabled(true); await presence.SyncAsync(); gate.SetEnabled(false); await presence.SyncAsync();
      Assert.Equal(("second-fixture-account", ReachAccountTests.OtherId), service.Withdrawn[^1]);
      service.Account = "fixture-account"; service.Device = ReachAccountTests.MacId;
      await presence.SyncAsync(); Assert.Equal(("fixture-account", ReachAccountTests.MacId), service.Withdrawn[^1]); Assert.Equal(3, service.Withdrawals);
    }
    finally { if (Directory.Exists(folder)) Directory.Delete(folder, true); }
  }
  [Fact]
  public async Task OffDuringPublishWithdrawsItsLateArrivalAndAQueuedEnablePublishesAfterTheOldWithdrawal()
  {
    var folder = Path.Combine(Path.GetTempPath(), "td-withdraw-race-" + Guid.NewGuid().ToString("N"));
    var publishEntered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously); var publishFinish = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    var withdrawEntered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously); var withdrawFinish = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    try
    {
      var service = new Service { FailFirst = false, BeforePublish = () => { publishEntered.TrySetResult(); return publishFinish.Task; },
        BeforeWithdraw = () => { withdrawEntered.TrySetResult(); return withdrawFinish.Task; } };
      var gate = new ReachAccountGate(folder, service, _ => { }); var relay = new ReachAccountTests.FakeRelay();
      var presence = new ReachPresence(gate, service, relay, () => new("fixture-host", "fixture-key", "Test PC"));
      gate.SetEnabled(true); var first = presence.SyncAsync(); await publishEntered.Task.WaitAsync(TimeSpan.FromSeconds(2));
      gate.SetEnabled(false); publishFinish.TrySetResult(); await withdrawEntered.Task.WaitAsync(TimeSpan.FromSeconds(2)); Assert.False(relay.Attached);
      gate.SetEnabled(true); service.BeforePublish = null; var enabled = presence.SyncAsync(); Assert.False(enabled.IsCompleted);
      withdrawFinish.TrySetResult(); await first; Assert.Equal(ReachPresenceStatus.Published, await enabled); Assert.True(service.Published); Assert.True(relay.Attached);
      await presence.SyncAsync(); Assert.Equal(1, service.Withdrawals);
    }
    finally { publishFinish.TrySetResult(); withdrawFinish.TrySetResult(); if (Directory.Exists(folder)) Directory.Delete(folder, true); }
  }
  [Fact]
  public async Task HttpWithdrawalCannotPickUpAnotherAccountsTokenAfterAnAwaitOrUnauthorizedRetry()
  {
    string? account = "fixture-account";
    var tokenEntered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    var token = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
    var http = new ReachAccountTests.FakeHttp(_ => new(200, "{}"u8.ToArray()));
    var service = new ReachAccountHttpService(new("https://reach.example.test/v1"), http, new(() => account, () => ReachAccountTests.MacId,
      _ => { tokenEntered.TrySetResult(); return token.Task; }, _ => new byte[64]));
    var withdrawal = service.WithdrawAsync(ReachAccountTests.MacId, "fixture-account"); await tokenEntered.Task.WaitAsync(TimeSpan.FromSeconds(2));
    account = "second-fixture-account"; token.TrySetResult("synthetic-access");
    await Assert.ThrowsAsync<ReachRefusedException>(() => withdrawal); Assert.Empty(http.Sent);
    account = "fixture-account";
    http = new(_ => { account = "second-fixture-account"; return new(401, "{}"u8.ToArray()); });
    service = new(new("https://reach.example.test/v1"), http, new(() => account, () => ReachAccountTests.MacId,
      _ => Task.FromResult("synthetic-access"), _ => new byte[64]));
    await Assert.ThrowsAsync<ReachRefusedException>(() => service.WithdrawAsync(ReachAccountTests.MacId, "fixture-account")); Assert.Single(http.Sent);
  }
  [Fact]
  public async Task AFailedDisableIsRetriedOnTheNextSyncWithoutASecondPress()
  {
    var folder = Path.Combine(Path.GetTempPath(), "td-withdraw-retry-" + Guid.NewGuid().ToString("N"));
    try
    {
      var service = new Service(); var gate = new ReachAccountGate(folder, service, _ => { });
      var relay = new ReachAccountTests.FakeRelay(); var presence = new ReachPresence(gate, service, relay, () => new("fixture-host", "fixture-key", "Test PC"));
      gate.SetEnabled(true); Assert.Equal(ReachPresenceStatus.Published, await presence.SyncAsync());
      gate.SetEnabled(false); await presence.SyncAsync(); Assert.False(gate.StillAdmitted("any-device")); Assert.False(relay.Attached);
      await presence.SyncAsync();
      Assert.Equal(2, service.Withdrawals); Assert.False(service.Published);
      gate.SetEnabled(true); Assert.Equal(ReachPresenceStatus.Published, await presence.SyncAsync());
    }
    finally { if (Directory.Exists(folder)) Directory.Delete(folder, true); }
  }
}
