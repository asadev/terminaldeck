using System.Text.Json;
using TerminalDeck.Core.Computers;
using TerminalDeck.Core.Remote;

namespace TerminalDeck.App.Integration;

public sealed partial class OtherComputersService
{
  private readonly System.Collections.Concurrent.ConcurrentDictionary<string, ComputerRouteIdentity> accountIdentities = new();
  private IReadOnlyList<ComputerConnection> ListedComputers(IEnumerable<ComputerConnection> connections) =>
    OtherComputersIdentity.EachOnce(connections, saved.Values.Select(s => new ComputerRouteIdentity(s.Id, s.Offer.HostId, s.Offer.PublicKey)).Concat(accountIdentities.Values), Services);
  public Func<ReachGuest?>? AccountGuest { get; set; }
  public async Task RefreshAccountMachinesAsync(CancellationToken ct = default)
  {
    if (!RemoteAllowed || AccountGuest?.Invoke() is not { } guest) return;
    foreach (var machine in await guest.ReachableAsync(ct: ct))
    {
      var id = ReachGuest.LinkId(machine.DeviceId);
      accountIdentities[id] = new(id, machine.HostId, machine.HostKey.ToArray());
      bool exists; lock (views) exists = views.ContainsKey(id);
      if (!exists) Set(new(id, machine.ShownName, machine.Platform, "Disconnected", null, [], []));
    }
  }
  /// 19 Nov free plan: a free account has no Cloud copy of its sessions, so the side panel reads them live. Every online
  /// computer of the account is joined through the relay, as the phones do, and kept joined by the usual retries.
  /// Returns how many computers that are on could not be joined (the caller logs it; no names).
  public async Task<int> ConnectAccountMachinesAsync(CancellationToken ct = default)
  {
    if (!RemoteAllowed || AccountGuest?.Invoke() is not { } guest) return 0;
    var missed = 0;
    foreach (var machine in await guest.ReachableAsync(fresh: true, ct: ct))
    {
      var id = ReachGuest.LinkId(machine.DeviceId);
      accountIdentities[id] = new(id, machine.HostId, machine.HostKey.ToArray());
      lock (views) { if (views.TryGetValue(id, out var current) && current.State is "Online" or "Connecting") continue; }
      // A computer that does not answer keeps its row's own plain note ("The live connection could not open").
      try { await ConnectAsync(id, ct, automatic: true); }
      catch (Exception ex) when (ex is not OutOfMemoryException && !ct.IsCancellationRequested) { missed++; }
    }
    return missed;
  }
  private async Task ConnectReachAsync(string id, CancellationToken ct, bool automatic)
  {
    RequireRemoteAccess();
    var guest = AccountGuest?.Invoke() ?? throw new InvalidOperationException("Sign in to your account to reach this computer.");
    var machine = (await guest.ReachableAsync(ct: ct)).SingleOrDefault(m => ReachGuest.LinkId(m.DeviceId) == id)
      ?? throw new InvalidOperationException("That computer is not reachable yet. Its saved conversation is still available.");
    accountIdentities[id] = new(id, machine.HostId, machine.HostKey.ToArray());
    await mutations.WaitAsync(ct);
    try
    {
      RequireRemoteAccess();
      if (automatic && approvalRefusals.ContainsKey(id)) return;
      if (links.ContainsKey(id)) return;
      var secrets = await guest.SecretsAsync(machine, ct);
      var channel = new ComputerChannel { LinkEngine = LinkEngine, RelayBearer = await guest.RelayTokenAsync(ct) };
      var stopped = new CancellationTokenSource(); wanted.TryAdd(id, 0);
      Set(new(id, machine.ShownName, machine.Platform, "Connecting", null, [], []));
      try
      {
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(ct, stopped.Token); deadline.CancelAfter(TimeSpan.FromSeconds(15));
        await channel.OpenAsync(new MachineOffer(secrets.Relay, secrets.HostId, secrets.HostPublicKey, machine.ShownName, machine.Platform), secrets.GuestKey, deadline.Token);
        await channel.SendAsync(new { t = "hello", protocol = 1, token = secrets.Credential, device = new { name = Environment.MachineName, platform = "win32" }, capabilities = channel.LinkCapabilities }, deadline.Token);
        var answer = await channel.ReceiveAsync(deadline.Token);
        RequireWelcome(answer);
        var caps = answer.TryGetProperty("capabilities", out var offered) && offered.ValueKind == JsonValueKind.Array ? offered.EnumerateArray().Select(c => c.GetString() ?? "").ToArray() : [];
        if (!ReferenceEquals(guest, AccountGuest?.Invoke())) throw new InvalidOperationException("The signed-in account changed while connecting.");
        RequireRemoteAccess();
        links[id] = (channel, stopped); AcceptSnapshot(id, answer);
        Set(new(id, machine.ShownName, machine.Platform, "Online", null, caps, [])); Frame?.Invoke(id, answer);
        _ = ReadAsync(id, channel, stopped); _ = RestoreWatchesAsync(id, stopped.Token);
      }
      catch (Exception ex)
      {
        await channel.DisposeAsync(); stopped.Dispose();
        if (ex is ApprovalRefusedException) ApprovalRefused(id);
        Set(new(id, machine.ShownName, machine.Platform, "Disconnected", ex is ApprovalRefusedException ? ex.Message + " Connect again after approval changes." : "The live connection could not open. Retrying automatically. The saved conversation is kept.", [], []));
        ScheduleReconnect(id); throw;
      }
    }
    finally { mutations.Release(); }
  }
  public async Task<string?> OpenCloudSessionAsync(string sessionId, string machineName, CancellationToken ct = default)
  {
    RequireRemoteAccess();
    var existing = List().FirstOrDefault(c => c.State == "Online" && Services(c.Id).Sessions.Any(s => Text(s, "id", "") == sessionId));
    if (existing is not null) return existing.Id;
    await RefreshAccountMachinesAsync(ct);
    var guest = AccountGuest?.Invoke(); if (guest is null) return null;
    var machines = await guest.ReachableAsync(ct: ct);
    var candidates = machines.Where(m => ReachMachine.Bare(m.ShownName).Equals(ReachMachine.Bare(machineName), StringComparison.OrdinalIgnoreCase) || ReachMachine.Bare(m.Name).Equals(ReachMachine.Bare(machineName), StringComparison.OrdinalIgnoreCase)).ToArray();
    foreach (var machine in candidates)
    {
      var id = ReachGuest.LinkId(machine.DeviceId);
      try
      {
        await ConnectAsync(id, ct);
        if (Services(id).Sessions.Any(s => Text(s, "id", "") == sessionId)) return id;
      }
      catch (Exception ex) when (ex is not OutOfMemoryException && !ct.IsCancellationRequested && candidates.Length > 1) { }
    }
    return null;
  }
  public async Task DisconnectAccountMachinesAsync()
  {
    string[] ids; lock (views) ids = views.Keys.Where(ReachGuest.IsReachLink).ToArray();
    foreach (var id in ids) await DisconnectAsync(id);
    lock (views) foreach (var id in views.Keys.Where(ReachGuest.IsReachLink).ToArray()) views.Remove(id);
    accountIdentities.Clear();
  }
}
