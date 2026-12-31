using System.Security.Cryptography;
using System.Text.Json;
using TerminalDeck.Core.Computers;
using TerminalDeck.Core.Remote;
using TerminalDeck.Core.Storage;
using TerminalDeck.Platform.Windows;

namespace TerminalDeck.App.Integration;

public sealed record SavedComputer(string Id, MachineOffer Offer, byte[] Identity, string Token, bool DrivesWindows = false);
public sealed record ComputerConnection(string Id, string Name, string Platform, string State, string? Note, string[] Capabilities, JsonElement[] Displays, string Fingerprint = "", string? AppVersion = null);

// Outbound credentials are private to this Windows user AND this app data root.
// They are separate from devices allowed to come into this computer.
public sealed partial class OtherComputersService : IAsyncDisposable
{
  private readonly JsonStateStore<byte[]> store;
  private readonly CurrentUserDpapi protector;
  private readonly System.Collections.Concurrent.ConcurrentDictionary<string, SavedComputer> saved = new();
  private readonly Dictionary<string, ComputerConnection> views = [];
  private readonly Dictionary<string, (ComputerChannel Channel, CancellationTokenSource Stop)> links = [];
  /// The direct link's engine (contract §11): connections ask for the link and, when offered, run on it only (the
  /// screen as H.264). Null: today's relay connection.
  public ILinkAnswerEngine? LinkEngine { get; set; }
  /// The path a computer's connection runs on now ("host", "internet", "turn"), or null (relay, or not connected).
  public string? LinkRoute(string id)
  {
    try { return links.TryGetValue(id, out var link) ? link.Channel.LinkRoute : null; }
    catch (InvalidOperationException) { return null; }
  }
  private readonly SemaphoreSlim mutations = new(1);
  public event Action? Changed;
  public event Action<string, JsonElement>? Frame;
  internal ComputerConnection? Connection(string id) { lock (views) return views.GetValueOrDefault(id); }
  // Existing panes use List for exact route health. Presentation must never
  // hide their connection id while a duplicate account route is online.
  public IReadOnlyList<ComputerConnection> List() { lock (views) return views.Values.OrderBy(v => v.Name).ToArray(); }
  public IReadOnlyList<ComputerConnection> PresentationList(Func<ComputerConnection, bool>? visible = null) { lock (views) return ListedComputers(visible is null ? views.Values : views.Values.Where(visible)); }
  internal string DataFolder { get; }
  public OtherComputersService(AppDataRoot root)
  {
    DataFolder = root.DirectoryPath;
    store = new(root, "other-computers-protected"); protector = new(root);
    System.Net.NetworkInformation.NetworkChange.NetworkAvailabilityChanged += NetworkChanged;
    if (store.Load() is not { } encrypted) return;
    var plain = protector.Unprotect(encrypted);
    try
    {
      foreach (var row in JsonSerializer.Deserialize<SavedComputer[]>(plain) ?? [])
      {
        if (row.Identity.Length != 32 || !PairingCode.IsHostId(row.Offer.HostId)) continue;
        saved[row.Id] = row;
        views[row.Id] = new(row.Id, row.Offer.Name, row.Offer.Platform, "Disconnected", null, [], [], PairingCode.Fingerprint(row.Offer.PublicKey));
      }
    }
    finally { CryptographicOperations.ZeroMemory(plain); }
  }
  private void Save()
  {
    var plain = JsonSerializer.SerializeToUtf8Bytes(saved.Values.ToArray());
    try { store.Save(protector.Protect(plain)); }
    finally { CryptographicOperations.ZeroMemory(plain); }
  }
  public async Task<string> PairAsync(string raw, CancellationToken ct)
  {
    RequirePaidAccess();
    var code = PairingCode.Normalize(raw) ?? throw new ArgumentException("Type the six-digit code shown on the other computer.");
    await mutations.WaitAsync(ct);
    try
    {
      RequirePaidAccess();
      using var lookup = await Task.Run(() => PairingCode.Derive(code), ct);
      using var guest = NoiseIdentity.Generate();
      await using var beacon = new ComputerChannel();
      await beacon.OpenAsync(new(RelayEndpoint.Default, lookup.HostId, lookup.Keys.PublicKey, "", ""), guest, ct);
      using var deadline = CancellationTokenSource.CreateLinkedTokenSource(ct); deadline.CancelAfter(TimeSpan.FromSeconds(15));
      var offer = MachineOffer.Decode(JsonSerializer.SerializeToUtf8Bytes(await beacon.ReceiveAsync(deadline.Token)));
      var seed = RandomNumberGenerator.GetBytes(32);
      try
      {
        using var identity = new NoiseIdentity(seed);
        await using var channel = new ComputerChannel(); await channel.OpenAsync(offer, identity, deadline.Token);
        await channel.SendAsync(new { t = "hello", protocol = 1, token = code, device = new { name = Environment.MachineName, platform = "win32" }, capabilities = browserDoor is null ? Array.Empty<string>() : new[] { "windows" } }, deadline.Token);
        var answer = await channel.ReceiveAsync(deadline.Token);
        if (answer.GetProperty("t").GetString() != "welcome" || !answer.TryGetProperty("token", out var token) || token.ValueKind != JsonValueKind.String || string.IsNullOrEmpty(token.GetString()))
          throw new ProtocolException("That computer did not return a pairing credential. Make a fresh code there and try again.");
        var id = offer.HostId;
        RequireRemoteAccess();
        if (saved.ContainsKey(id)) throw new InvalidOperationException("That computer is already paired. Connect it from the list.");
        saved[id] = new(id, offer, seed.ToArray(), token.GetString()!);
        try { Save(); } catch { saved.TryRemove(id, out _); throw; }
        Set(new(id, offer.Name, offer.Platform, "Awaiting approval", "Choose Let it in on that computer, then Connect here.", [], [], PairingCode.Fingerprint(offer.PublicKey)));
        return id;
      }
      finally { CryptographicOperations.ZeroMemory(seed); }
    }
    finally { mutations.Release(); }
  }
  private sealed class ApprovalRefusedException(string message) : Exception(message);
  private static void RequireWelcome(JsonElement answer)
  {
    if (Text(answer, "t", "") == "welcome") return;
    if (Text(answer, "t", "") == "error") throw new ApprovalRefusedException(Text(answer, "message", "That computer has not approved this connection."));
    throw new ProtocolException("That computer did not send a connection welcome.");
  }
  private void ApprovalRefused(string id) { approvalRefusals[id] = 0; wanted.TryRemove(id, out _); }
  public async Task ConnectAsync(string id, CancellationToken ct = default, bool automatic = false)
  {
    RequireRemoteAccess();
    if (automatic && approvalRefusals.ContainsKey(id)) return;
    if (!automatic) approvalRefusals.TryRemove(id, out _);
    if (ReachGuest.IsReachLink(id)) { await ConnectReachAsync(id, ct, automatic); return; }
    await mutations.WaitAsync(ct);
    try
    {
      RequireRemoteAccess();
      if (automatic && approvalRefusals.ContainsKey(id)) return;
      if (links.ContainsKey(id)) return;
      if (!saved.TryGetValue(id, out var row)) throw new ArgumentException("Choose a paired computer.");
      wanted.TryAdd(id, 0);
      var stop = new CancellationTokenSource(); var channel = new ComputerChannel { LinkEngine = LinkEngine };
      Set(new(id, row.Offer.Name, row.Offer.Platform, "Connecting", null, [], [], PairingCode.Fingerprint(row.Offer.PublicKey)));
      try
      {
        using var identity = new NoiseIdentity(row.Identity);
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(ct, stop.Token); deadline.CancelAfter(TimeSpan.FromSeconds(15));
        await channel.OpenAsync(row.Offer, identity, deadline.Token);
        // link.dc2 + link.only: everything after the welcome on the direct link when the other computer offers it (§11).
        await channel.SendAsync(new { t = "hello", protocol = 1, token = row.Token, device = new { name = Environment.MachineName, platform = "win32" }, capabilities = (browserDoor is null ? Array.Empty<string>() : new[] { "windows" }).Concat(channel.LinkCapabilities).ToArray() }, deadline.Token);
        var answer = await channel.ReceiveAsync(deadline.Token);
        RequireWelcome(answer);
        var caps = answer.GetProperty("capabilities").EnumerateArray().Take(128).Select(c => c.GetString() ?? "").ToArray();
        RequireRemoteAccess();
        links[id] = (channel, stop);
        AcceptSnapshot(id, answer);
        Set(new(id, row.Offer.Name, Text(answer, "hostPlatform", row.Offer.Platform), "Online", null, caps, [], PairingCode.Fingerprint(row.Offer.PublicKey), Text(answer, "appVersion", Text(answer, "version", ""))));
        Frame?.Invoke(id, answer);
        _ = ReadAsync(id, channel, stop);
        _ = RestoreWatchesAsync(id, stop.Token);
        if (caps.Contains("sims")) await channel.SendAsync(new { t = "sims.list", rid = "computers-displays" }, ct);
      }
      catch (Exception ex)
      {
        await channel.DisposeAsync(); stop.Dispose();
        if (ex is ApprovalRefusedException) ApprovalRefused(id);
        Set(new(id, row.Offer.Name, row.Offer.Platform, "Disconnected", ex is ApprovalRefusedException ? ex.Message + " Connect again after approval changes." : "Couldn’t connect. Check connectivity on that computer. Retrying automatically.", [], [], PairingCode.Fingerprint(row.Offer.PublicKey)));
        ScheduleReconnect(id); throw;
      }
    }
    finally { mutations.Release(); }
  }
  private async Task ReadAsync(string id, ComputerChannel channel, CancellationTokenSource stop)
  {
    Exception? failure = null;
    try
    {
      while (!stop.IsCancellationRequested)
      {
        var frame = await channel.ReceiveAsync(stop.Token);
        stop.Token.ThrowIfCancellationRequested();
        RequireRemoteAccess();
        var tag = frame.GetProperty("t").GetString();
        // One refused message (Work or Look only access, a paid kind) leaves the connection up.
        if (ComputerRefusal.EndsConnection(frame)) throw new ApprovalRefusedException(Text(frame, "message", "The other computer changed access."));
        AcceptSnapshot(id, frame);
        CompleteRequest(id, frame);
        if (tag == "window.call") _ = ServeBrowserAsync(id, frame.Clone(), stop.Token);
        if (tag is "net.data" or "net.ack" or "net.close" or "tunnel.closed") await HandlePortAsync(id, frame);
        if (tag == "sims.rows" && frame.TryGetProperty("devices", out var devices))
        {
          ComputerConnection? view; lock (views) views.TryGetValue(id, out view);
          if (view is not null) Set(view with { Displays = devices.EnumerateArray().Where(d => Text(d, "platform", "") is "mac" or "windows").Take(32).Select(d => d.Clone()).ToArray() });
        }
        Frame?.Invoke(id, frame);
      }
    }
    catch (Exception ex) when (ex is IOException or System.Net.WebSockets.WebSocketException or ProtocolException or ApprovalRefusedException or OperationCanceledException or JsonException or InvalidOperationException)
    {
      failure = ex;
    }
    finally
    {
      var owned = false;
      await mutations.WaitAsync();
      try
      {
        if (links.TryGetValue(id, out var current) && ReferenceEquals(current.Channel, channel))
        {
          owned = true;
          if (failure is ApprovalRefusedException) ApprovalRefused(id);
          // The state and every dependent resource belong to this generation.
          // Detach them before another connection can acquire this id.
          var view = Connection(id);
          if (view is not null && !stop.IsCancellationRequested)
          {
            var note = failure is ApprovalRefusedException ? failure.Message + " Connect again after approval changes." : failure is IOException { Message: LinkGuest.Unreachable } ? "Can't reach " + view.Name + " — this network blocks the direct connection. Retrying automatically." : "The connection ended. Connect again to resume.";
            Set(view with { State = "Disconnected", Note = note, Displays = [] });
          }
          stop.Cancel(); CancelUpload(id); RevokeBrowser(id); DropConnectionPorts(id); FailRequests(id);
          links.Remove(id);
        }
      }
      finally { mutations.Release(); }
      await channel.DisposeAsync(); stop.Dispose();
      if (owned) ScheduleReconnect(id);
    }
  }
  public async Task SendAsync(string id, object message, CancellationToken ct = default)
  {
    RequireRemoteAccess();
    ComputerChannel channel;
    await mutations.WaitAsync(ct);
    try { channel = links.TryGetValue(id, out var link) ? link.Channel : throw new InvalidOperationException("Connect that computer first."); }
    finally { mutations.Release(); }
    await channel.SendAsync(message, ct);
  }
  public async Task DisconnectAsync(string id)
  {
    wanted.TryRemove(id, out _);
    CancelUpload(id);
    RevokeBrowser(id);
    foreach (var reach in reaches.Values.Where(r => r.Computer == id)) await ClosePortAsync(id, reach.Remote);
    FailRequests(id);
    await mutations.WaitAsync();
    try { if (links.Remove(id, out var link)) { link.Stop.Cancel(); await link.Channel.DisposeAsync(); } }
    finally { mutations.Release(); }
    ComputerConnection? view; lock (views) views.TryGetValue(id, out view); if (view is not null) Set(view with { State = "Disconnected", Note = null, Displays = [] });
  }
  public async Task ForgetAsync(string id)
  {
    if (ReachGuest.IsReachLink(id))
    {
      await DisconnectAsync(id); lock (views) views.Remove(id); Changed?.Invoke(); return;
    }
    await DisconnectAsync(id); await mutations.WaitAsync();
    try
    {
      if (!saved.TryRemove(id, out var row)) return;
      try { Save(); } catch { saved[id] = row; throw; }
      CryptographicOperations.ZeroMemory(row.Identity); lock (views) views.Remove(id); Changed?.Invoke();
    }
    finally { mutations.Release(); }
  }
  private void Set(ComputerConnection view) { lock (views) views[view.Id] = view; Changed?.Invoke(); }
  public static string Text(JsonElement value, string field, string fallback) => value.ValueKind == JsonValueKind.Object && value.TryGetProperty(field, out var found) && found.ValueKind == JsonValueKind.String ? found.GetString() ?? fallback : fallback;
  public async ValueTask DisposeAsync()
  {
    string[] ids; await mutations.WaitAsync(); try { ids = links.Keys.ToArray(); } finally { mutations.Release(); }
    lifetime.Cancel();
    System.Net.NetworkInformation.NetworkChange.NetworkAvailabilityChanged -= NetworkChanged;
    foreach (var id in ids) await DisconnectAsync(id);
    foreach (var row in saved.Values) CryptographicOperations.ZeroMemory(row.Identity);
  }
}
