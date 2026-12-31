namespace TerminalDeck.Core.Cloud;

// W3 wiring: the bridge from the signed-in account to the sync engine. It builds the engine only while the account is
// signed in with "Use Cloud on this PC" on (the account's SyncIdentity), and drops it the moment either ends. While it
// runs: a round now, then one every few minutes, plus a round on each hint of the live event connection; the account is
// asked again now and then (in automatic trust mode new devices join this PC's list there); a device this PC newly
// trusts has what waited from it released at once. With no record kind registered the engine is built but stays idle:
// no timer, no event connection, no request, no file written. 7C-1 registers Deck Memory.

/// What the bridge takes from the platform. `Store(subject)`: the account's own sync folder. `Http` is called only when
/// a round actually sends. `Owners(subject, deviceId)`: the record kinds this PC syncs for that account (Deck Memory).
public sealed record CloudSyncPlatform(Func<string, CloudSyncStore> Store, Func<ICloudSyncHttp> Http, ICloudSyncSocketFactory Sockets, CloudSyncEndpoint Endpoint,
  Func<string, string, IReadOnlyList<ICloudSyncAdapter>> Owners, Func<long>? Clock = null, CloudSecretsPlatform? Secrets = null);

/// Saved passwords on this PC. `Slots(subject, deviceId)`: the protected slots of the key (Windows: DPAPI). `Folder(subject)`:
/// the account's own saved-passwords state folder (keyed marks, the sealed Bins, kept conflicts). `Stores(subject,
/// deviceId, serviceNow)`: the travelling stores, each already under the delete rule (none yet = the key still travels).
public sealed record CloudSecretsPlatform(Func<string, string, ICloudSecretsSlots> Slots, Func<string, string> Folder,
  Func<string, string, Func<long?>, IReadOnlyList<ICloudSecretsStore>>? Stores = null);

public sealed class CloudSyncBridge : IDisposable
{
  public static readonly TimeSpan RoundEvery = TimeSpan.FromMinutes(5);
  public static readonly TimeSpan AccountEvery = TimeSpan.FromMinutes(15);
  public static readonly TimeSpan HaltGrace = TimeSpan.FromSeconds(2);

  private sealed class Running(string subject, string deviceId, CloudSyncEngine engine, CloudFeedClient client, LazySyncHttp http, CancellationTokenSource stop,
    CloudSecretsLane? secrets = null)
  {
    public CloudSecretsLane? Secrets { get; } = secrets;
    public int RemovedSightings;
    public string Subject { get; } = subject;
    public string DeviceId { get; } = deviceId;
    public CloudSyncEngine Engine { get; } = engine;
    public CloudFeedClient Client { get; } = client;
    public LazySyncHttp Http { get; } = http;
    public CancellationTokenSource Stop { get; } = stop;
    public SemaphoreSlim Poke { get; } = new(0, 1);
    public HashSet<string>? Trusted;
    public long AccountAskedAt;
  }

  private readonly ICloudSyncAccount account;
  private readonly CloudSyncPlatform platform;
  private readonly Action<string> log;
  private readonly Func<TimeSpan, CancellationToken, Task> delay;
  private readonly Func<long> now;
  private readonly object gate = new();
  private Running? running;
  private CloudSyncState? status;
  private bool started, disposed;
  private CancellationTokenSource? setupRetry;

  public CloudSyncBridge(ICloudSyncAccount account, CloudSyncPlatform platform, Action<string>? log = null, Func<TimeSpan, CancellationToken, Task>? delay = null)
  {
    this.account = account; this.platform = platform; this.log = log ?? (_ => { });
    this.delay = delay ?? Task.Delay; now = platform.Clock ?? (() => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
  }

  /// What the Cloud page shows under "Use Cloud on this PC"; null while sync is not running (signed out, or Cloud off).
  public CloudSyncState? Status { get { lock (gate) return status; } }
  public event Action<CloudSyncState?>? StatusChanged;
  /// The engine while it runs (tests and diagnostics).
  public CloudSyncEngine? Engine { get { lock (gate) return running?.Engine; } }
  /// The service's clock in ms (CloudFeedClient.KnownServiceNow: the learned offset, or the moment the service accepted
  /// this PC's own signed time, counted forward on the steady clock), null while not known.
  public long? ServiceNow { get { lock (gate) return running?.Client.KnownServiceNow(); } }
  /// This account's saved-passwords hand-over while it runs: the Cloud page shows waiting devices from it, and only a
  /// person's press there answers one.
  public CloudSecretsHandover? Secrets { get { lock (gate) return running?.Secrets?.Handover; } }
  /// Every event of the account's socket, after the sync's own nudge (reach by sign-in takes `devices`, `gate`, `hello`).
  public event Action<CloudSyncEvent>? AccountEvent;

  /// Follows the account from now on. Builds nothing unless the account is already signed in with Cloud on.
  public void Start()
  {
    lock (gate) { if (started || disposed) return; started = true; }
    account.Changed += OnAccount;
    if (account is CloudAccountClient lifecycle) lifecycle.RemoteDeviceRemoved += ForgetRemovedDevice;
    OnAccount(account.Snapshot);
  }
  private void ForgetRemovedDevice(string subject, string deviceId)
  {
    if (platform.Secrets is not { } secrets) return;
    try { secrets.Slots(subject, deviceId).RemoveAll(); }
    catch (Exception error) when (error is not OutOfMemoryException)
    {
      log("cloud sign-out: this device's password-key slots could not be removed; retrying before forgetting its identity");
      throw;
    }
  }

  private void OnAccount(CloudSnapshot snapshot)
  {
    Running? stop = null, start = null; var launch = false; IReadOnlyCollection<string>? release = null;
    lock (gate)
    {
      if (disposed) return;
      var identity = account.SyncIdentity;
      if (running is { } r && (identity is null || identity.Value.Subject != r.Subject || identity.Value.DeviceId != r.DeviceId)) { stop = r; running = null; }
      if (identity is { } id && running is null)
      {
        start = Build(id.Subject, id.DeviceId);
        running = start; launch = true;
      }
      if (running is { } current)
      {
        var trusted = snapshot.DeviceRows.Where(d => !d.ThisDevice && d.Trust is { Standing: CloudTrustStanding.Trusted, Removed: false, KeyChanged: false })
          .Select(d => d.DeviceId).ToHashSet(StringComparer.Ordinal);
        if (current.Trusted is { } before && trusted.Except(before).ToArray() is { Length: > 0 } added) release = added;
        current.Trusted = trusted;
      }
    }
    if (stop is not null) Halt(stop);
    if (launch) Launch(start);
    else if (stop is not null) Publish(null);
    if (release is not null && running is { } live && live.Engine.HasKinds) _ = ReleaseAsync(live, release);
  }

  private Running? Build(string subject, string deviceId)
  {
    var stage = "sync state";
    try
    {
      var store = platform.Store(subject);
      stage = "transport";
      var http = new LazySyncHttp(platform.Http);
      var client = new CloudFeedClient(platform.Endpoint, subject, account, http, store, platform.Clock);
      CloudSyncEngine? built = null; Running? made = null;
      stage = "saved passwords";
      var secrets = BuildSecrets(subject, deviceId, client, store, () => built, () => made);
      stage = "record owners";
      var owners = platform.Owners(subject, deviceId);
      stage = "feed ledger";
      var engine = built = new CloudSyncEngine(subject, deviceId, client, store, account.SyncTrust, account.SignPack, owners, log, platform.Clock,
        secrets);
      engine.WorkReady += () => { if (made is { } live) Nudge(live); };
      // The account was just asked (that is what started this); the next ask is due a while from now.
      return made = new(subject, deviceId, engine, client, http, new CancellationTokenSource(), secrets?.Lane) { AccountAskedAt = now() };
    }
    catch (Exception error) when (error is not OutOfMemoryException)
    {
      log("cloud sync: setup " + stage + " failed: " + (error is CloudFailure { Code: "sync_state_damaged" } ? "damaged sync/state.json (kept aside)" : CloudRefusal.Word(CloudRefusal.Classify(error))));
      return null;
    }
  }

  /// Saved passwords for this account and device (null when the platform or the account does not take them). Built
  /// inert: nothing is asked of anyone until the loop starts.
  private CloudSecretsClass? BuildSecrets(string subject, string deviceId, CloudFeedClient client, CloudSyncStore store, Func<CloudSyncEngine?> engine, Func<Running?> running)
  {
    if (platform.Secrets is not { } sp || account is not ICloudSecretsAccount secretsAccount || secretsAccount.SecretsDevice is not { } device || device.DeviceId != deviceId) return null;
    var folder = sp.Folder(subject);
    var control = new CloudSecretsControl(client.SecretsCallAsync, client.DevicesAsync);
    var handover = new CloudSecretsHandover(subject, device, account.SignPack, secretsAccount.SecretsSharedSecret, new CloudSecretsLocalKeys(sp.Slots(subject, deviceId)),
      control, CloudSecretsAutoTrust.FromList(() => secretsAccount.SecretsTrust), () => account.SyncIdentity is { } id && id.Subject == subject, client.ServiceNow, log);
    var content = new CloudSecretsContent(subject, deviceId, handover);
    var known = new CloudSecretsKnownStore(Path.Combine(folder, "known"));
    var conflicts = new CloudSecretsKeptConflicts(Path.Combine(folder, "kept-conflicts"));
    var adapters = (sp.Stores?.Invoke(subject, deviceId, client.KnownServiceNow) ?? [])
      .Where(s => CloudSecretsDomains.Admitted(s.SourceId, s.Domain))
      .Select(s => new CloudSecretsLogicalAdapter(s, content, deviceId, known, store.OutboxId, op => engine()?.StillQueued(op) ?? true, conflicts.Keep, log)).ToArray();
    var lane = new CloudSecretsLane(handover, adapters, () => { if (running() is { } r) Nudge(r); }, client.ServiceNow, log);
    // B4: ANOTHER device signed this PC out. The service's word is taken only when it comes twice: the first sighting
    // asks once more; the second removes this device id's Cloud keys (never any data).
    client.RemovedByAnotherDevice += (name, at) =>
    {
      if (running() is not { } r) return;
      var seen = Interlocked.Increment(ref r.RemovedSightings);
      if (seen == 1) _ = Task.Run(async () => { try { await control.StatusAsync(); } catch (Exception) { } });
      else if (seen == 2) { SignedOutElsewhere = (CloudTrustStore.PlainName(name), at); handover.ForgetAfterRemoteSignOut(); }
    };
    return new(content, adapters, new CloudFileSlot(Path.Combine(folder, "ledger-secrets.json")), lane);
  }
  /// Who signed this PC out and when (ms), once the service said so twice; for the Profile line. Null otherwise.
  public (string Name, long At)? SignedOutElsewhere { get; private set; }

  private void Launch(Running? r)
  {
    if (r is null)
    {
      Publish(new(CloudSyncPhase.Waiting, 0, 0, "this PC's sync setup failed; retrying", 0, 0, 0, 0, 0));
      lock (gate)
      {
        if (setupRetry is not null || disposed) return;
        setupRetry = new();
        _ = RetrySetupAsync(setupRetry.Token);
      }
      return;
    }
    Publish(r.Engine.State());
    if (!r.Engine.HasKinds) return; // Idle and silent: nothing on this PC syncs yet.
    var ct = r.Stop.Token;
    _ = Task.Run(() => LoopAsync(r, ct), CancellationToken.None);
    if (r.Secrets is { } secrets) _ = Task.Run(secrets.CatchUpAsync, CancellationToken.None);
    _ = Task.Run(async () =>
    {
      try
      {
        await r.Client.ListenAsync(platform.Sockets, e =>
        {
          if (e.Type is "hello" or "changed") Nudge(r);
          // Saved passwords' notices: the key's hand-over, a key change, a device that joined or left.
          if (e.Type is "hello" or "vault" or "approval" or "devices" && r.Secrets is { } lane) _ = Task.Run(() => lane.EventAsync(e.Type, e.Payload), CancellationToken.None);
          // Every event also to the app (reach by sign-in takes devices, gate, hello).
          try { AccountEvent?.Invoke(e); } catch (Exception error) when (error is not OutOfMemoryException) { }
          return Task.CompletedTask;
        }, ct, delay);
      }
      catch (Exception error) when (error is not OutOfMemoryException) { if (!ct.IsCancellationRequested) log("cloud sync: events failed: " + CloudRefusal.Word(CloudRefusal.Classify(error))); }
    }, CancellationToken.None);
  }
  private async Task RetrySetupAsync(CancellationToken ct)
  {
    try
    {
      for (var attempt = 0; ; attempt++)
      {
        await delay(TimeSpan.FromSeconds(Math.Min(300, 30 * (1 << Math.Min(attempt, 4)))), ct);
        lock (gate) if (disposed || running is not null || account.SyncIdentity is null) return;
        OnAccount(account.Snapshot);
        lock (gate) if (running is not null) return;
      }
    }
    catch (OperationCanceledException) when (ct.IsCancellationRequested) { }
    finally { lock (gate) { setupRetry?.Dispose(); setupRetry = null; } }
  }

  private static void Nudge(Running r) { try { if (r.Poke.CurrentCount == 0) r.Poke.Release(); } catch (SemaphoreFullException) { } catch (ObjectDisposedException) { } }

  private async Task LoopAsync(Running r, CancellationToken ct)
  {
    try
    {
      while (!ct.IsCancellationRequested)
      {
        await RoundAsync(r, ct);
        using var wake = CancellationTokenSource.CreateLinkedTokenSource(ct);
        var retry = r.Engine.NextSecretSaveDelay;
        var wait = retry is { } due && due < RoundEvery ? (due > TimeSpan.Zero ? due : TimeSpan.FromMilliseconds(1)) : RoundEvery;
        var timer = delay(wait, wake.Token);
        var poked = r.Poke.WaitAsync(wake.Token);
        await Task.WhenAny(timer, poked);
        await wake.CancelAsync();
        try { await Task.WhenAll(timer, poked); } catch (OperationCanceledException) { }
      }
    }
    catch (OperationCanceledException) when (ct.IsCancellationRequested) { }
    catch (Exception error) when (error is not OutOfMemoryException) { log("cloud sync: stopped: " + CloudRefusal.Word(CloudRefusal.Classify(error))); }
  }

  private async Task<CloudSyncState> RoundAsync(Running r, CancellationToken ct)
  {
    if (now() - r.AccountAskedAt >= (long)AccountEvery.TotalMilliseconds)
    {
      r.AccountAskedAt = now();
      try { await account.RefreshAsync(ct); }
      catch (Exception error) when (error is not OperationCanceledException and not OutOfMemoryException) { }
    }
    ct.ThrowIfCancellationRequested();
    if (r.Secrets is { } secrets) await secrets.RoundAsync();
    var state = await r.Engine.SyncAsync(ct);
    if (IsCurrent(r)) Publish(state);
    return state;
  }

  private async Task ReleaseAsync(Running r, IReadOnlyCollection<string> devices)
  {
    try { await r.Engine.ReleaseHeldAsync(devices, r.Stop.Token); if (IsCurrent(r)) Publish(r.Engine.State()); }
    catch (Exception error) when (error is not OutOfMemoryException) { }
  }

  /// The page's "Sync now": clears a stop the person can clear and runs one round at once. Null while sync is not running.
  public async Task<CloudSyncState?> SyncNowAsync(CancellationToken ct = default)
  {
    Running? r; lock (gate) r = running;
    if (r is null) return null;
    if (!r.Engine.HasKinds) return r.Engine.State();
    r.Client.Backoff.Resume(userRetry: true);
    using var both = CancellationTokenSource.CreateLinkedTokenSource(ct, r.Stop.Token);
    try { return await RoundAsync(r, both.Token); }
    catch (OperationCanceledException) when (r.Stop.IsCancellationRequested) { return Status; }
  }

  private bool IsCurrent(Running r) { lock (gate) return ReferenceEquals(running, r); }

  private void Publish(CloudSyncState? next)
  {
    lock (gate) status = next;
    try { StatusChanged?.Invoke(next); } catch (Exception error) when (error is not OutOfMemoryException) { }
  }

  /// Signed out, Cloud turned off, or the app closing: the loop and the event connection end, the memory keys held in
  /// memory are forgotten, and the HTTP client (if one was ever made) is closed. Nothing is deleted.
  private void Halt(Running r)
  {
    r.Stop.Cancel();
    _ = Task.Run(async () =>
    {
      // Give a round in flight a moment to see the cancellation before its keys are dropped. The wait is the
      // bridge's own injectable one, so tests never sleep through it.
      try { await delay(HaltGrace, CancellationToken.None); } catch (Exception) { }
      r.Engine.Forget(); r.Http.Dispose();
    });
  }

  public void Dispose()
  {
    Running? r;
    lock (gate) { if (disposed) return; disposed = true; r = running; running = null; status = null; }
    account.Changed -= OnAccount;
    setupRetry?.Cancel();
    if (account is CloudAccountClient lifecycle) lifecycle.RemoteDeviceRemoved -= ForgetRemovedDevice;
    if (r is not null) { r.Stop.Cancel(); r.Engine.Forget(); r.Http.Dispose(); }
  }
}

/// Makes the sync HTTP client on the first request that is actually sent, never before.
public sealed class LazySyncHttp(Func<ICloudSyncHttp> make) : ICloudSyncHttp, IDisposable
{
  private readonly object gate = new();
  private ICloudSyncHttp? inner;
  private bool closed;
  public bool Created { get { lock (gate) return inner is not null; } }
  public Task<CloudSyncHttpResponse> SendAsync(CloudSyncHttpRequest request, CancellationToken ct)
  {
    ICloudSyncHttp made;
    lock (gate) { if (closed) throw new OperationCanceledException(); made = inner ??= make(); }
    return made.SendAsync(request, ct);
  }
  public void Dispose()
  {
    ICloudSyncHttp? made;
    lock (gate) { closed = true; made = inner; inner = null; }
    (made as IDisposable)?.Dispose();
  }
}
