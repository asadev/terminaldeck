using System.Globalization;
using System.Security.Cryptography;

namespace TerminalDeck.Core.Cloud;

// W3 engine (the Mac's CloudSyncEngine.swift, memory class only): capture → outbox → sealed, signed pack → push; pull →
// judged by THIS PC's trusted list (slice 2, CloudJudgedFeed) → apply, hold or refuse → recorded. No first upload: a
// device's baseline is its ordinary records in ordinary signed packs. Saved passwords (the secrets class) keep their
// own position and their own judged loop (CloudSecretsEngine.cs); memory passes their feed positions over.

/// Where an incoming record came from. `DeviceId` is the verified signer, never the pack's own origin field.
public sealed record CloudImportOrigin(string DeviceId, ulong Seq, long? CommittedAt, bool Late);

/// One record kind's owner (Deck Memory here; projects and agents in W4). Every call is the owner's own narrow path.
public interface ICloudSyncAdapter
{
  /// The kinds (domains) this owner takes, e.g. `brain/memory/i05`.
  IReadOnlyCollection<string> Domains { get; }
  /// This PC's own new records since the last committed capture, in order. Ids are derived from content, so a capture
  /// repeated after a crash makes the same ids. `stampNow` is the service-corrected clock (ms).
  Task<CloudCapture> CaptureAsync(Func<long> stampNow, CancellationToken ct);
  /// Applies one incoming record. Must be a no-op for a record it already holds (same op id): a crash between apply and
  /// the engine's record applies it again.
  Task ApplyAsync(CloudOperation operation, CloudImportOrigin origin, CancellationToken ct);
  /// Called once a pack's records were applied and before the engine records them as applied: the owner makes what it
  /// wrote durable here (once per pack, not once per record). A crash before it applies the pack again.
  Task SettleAsync(CancellationToken ct) => Task.CompletedTask;
  /// Batched kinds (project folders): bytes of records one capture hands over, and whether more waits to be handed.
  /// The engine takes the next batch in the same round once this kind's queue is under it. Null = not batched.
  long? CaptureBytes => null;
  bool MoreToCapture => false;
  /// The engine read the whole feed (a pull ended without a failure). An owner that holds its first copy back until it
  /// has taken in what the devices it trusts already saved (the Mac's rule, hand-back 4) answers true the first time;
  /// the engine then captures and sends again in the same round.
  bool FeedRead() => false;
}
/// A capture: its records, and `Commit` that the engine calls once they are durably queued.
public sealed record CloudCapture(IReadOnlyList<CloudOperation> Operations, Action Commit)
{
  public static CloudCapture None { get; } = new([], () => { });
}

public enum CloudSyncPhase { Level, Sending, Receiving, Waiting, Idle }
/// What the Cloud page shows: "Level with your Cloud", "Sending n", "Receiving n", "Waiting: reason"; Idle when no record
/// kind on this PC syncs (no owner registered): nothing is sent or asked.
public sealed record CloudSyncState(CloudSyncPhase Phase, int Sending, int Receiving, string? Waiting, int HeldPacks, int HeldDevices, int RefusedPacks, int KindWaiting, int Parked, bool NeedsAction = false)
{
  public string Line => Phase switch
  {
    CloudSyncPhase.Level => "Level with your Cloud",
    CloudSyncPhase.Sending => "Sending " + Sending.ToString(CultureInfo.InvariantCulture),
    CloudSyncPhase.Receiving => "Receiving " + Receiving.ToString(CultureInfo.InvariantCulture),
    CloudSyncPhase.Idle => NothingSyncs,
    _ => (NeedsAction ? "Waiting: " : "") + Waiting
  };
  public const string NothingSyncs = "Nothing on this PC syncs yet: this version only keeps the PC in your account.";
  public static CloudSyncState Idle { get; } = new(CloudSyncPhase.Idle, 0, 0, null, 0, 0, 0, 0, 0);
}

public sealed partial class CloudSyncEngine
{
  public const string FirstUploadPassedOver = "first-upload-passed-over";
  /// Sync-store key prefix of an incoming record its owner refused for good (value: the refusal code).
  public const string RefusedRecordPrefix = "refusedRecord.";
  public const int MaximumPackOps = 256, MaximumPackPlainBytes = 240_000;
  private readonly string subject, deviceId;
  private readonly CloudFeedClient client;
  private readonly CloudSyncStore store;
  private readonly ICloudDeviceTrust trust;
  private readonly Func<byte[], byte[]> sign;
  private readonly Dictionary<string, ICloudSyncAdapter> adapters = new(StringComparer.Ordinal);
  private readonly List<ICloudSyncAdapter> owners = [];
  private readonly Action<string> log;
  private readonly Func<long> now;
  private readonly SemaphoreSlim busy = new(1, 1);
  private readonly CancellationTokenSource lifetime = new();
  private int forgotten;
  private readonly System.Collections.Concurrent.ConcurrentDictionary<int, byte[]> keys = new();
  private readonly Dictionary<ICloudSyncAdapter, SemaphoreSlim> ownerGates = [];
  private readonly System.Collections.Concurrent.ConcurrentDictionary<ICloudSyncAdapter, Task<int>> captures = new();
  private readonly System.Collections.Concurrent.ConcurrentDictionary<ulong, Task> placements = new();
  private readonly System.Collections.Concurrent.ConcurrentDictionary<Task, byte> notifications = new();
  private readonly System.Collections.Concurrent.ConcurrentDictionary<Task, byte> outstanding = new();
  public static readonly TimeSpan OwnerSlice = TimeSpan.FromMilliseconds(100);
  public event Action? WorkReady;
  /// Diagnostics/harness: a round is bounded; its owner tasks and ready feed slices may still need another turn.
  public bool HasScheduledWork => client.Backoff.MaySend && lastFailure is null
    && (captures.Count > 0 || placements.Count > 0 || Feed.CatchUpPending || SecretsFeed?.CatchUpPending == true || sendSlicePending || kindSlicePending || spaceUpload is not null || spaceHistoryPending);
  public Task PendingOwnerWork => Task.WhenAll(outstanding.Keys);
  private readonly System.Collections.Concurrent.ConcurrentDictionary<ulong, CloudChangeEntry> links = new();
  private ulong knownHead;
  private string? lastFailure;
  private bool projectFileTurn = true;
  private bool sendSlicePending;
  private bool kindSlicePending;
  public CloudFeedLedger Ledger { get; }
  public CloudJudgedFeed Feed { get; }
  /// False when no record kind is registered here: every round is then a no-op that sends and asks nothing.
  public bool HasKinds => adapters.Count > 0 || secretAdapters.Count > 0;

  /// `sign`: this device's ES256 signature (raw r||s, 64 bytes) over the given bytes. Windows: CloudDeviceKeys.
  public CloudSyncEngine(string subject, string deviceId, CloudFeedClient client, CloudSyncStore store, ICloudDeviceTrust trust,
    Func<byte[], byte[]> sign, IEnumerable<ICloudSyncAdapter> owners, Action<string>? log = null, Func<long>? now = null, CloudSecretsClass? secrets = null)
  {
    CloudBytes.TransportId(deviceId);
    if (store.Subject != subject) throw new CloudFailure("unsafe_configuration");
    this.subject = subject; this.deviceId = deviceId; this.client = client; this.store = store; this.trust = trust; this.sign = sign;
    this.log = log ?? (_ => { }); this.now = now ?? (() => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
    foreach (var owner in owners)
    {
      this.owners.Add(owner);
      foreach (var domain in owner.Domains) if (!adapters.TryAdd(domain, owner)) throw new CloudFailure("invalid_request");
    }
    Ledger = new CloudFeedLedger(store.LedgerSlot, this.now);
    Feed = new CloudJudgedFeed(subject, "brain", new LinkedFeed(this), new Sink(this), trust, Ledger);
    UseSecrets(secrets);
    foreach (var owner in this.owners.Concat(secretOwners)) ownerGates.TryAdd(owner, new(1, 1));
    InitializeSpaceHistory();
  }

  // ---- One round: capture, send, receive ----

  /// One round, serialised. Each failed step writes ONE plain line (`cloud sync: <what> failed: <kind>`) and the round
  /// goes on with the next step where that is safe.
  public async Task<CloudSyncState> SyncAsync(CancellationToken ct)
  {
    if (!HasKinds) return CloudSyncState.Idle;
    await busy.WaitAsync(ct);
    try
    {
      Feed.MaximumPagesPerPull = 2;
      if (SecretsFeed is { } secretsFeed) secretsFeed.MaximumPagesPerPull = 2;
      lastFailure = null;
      kindSlicePending = false;
      if (!client.Backoff.MaySend) return State();
      if (!await StepAsync("capture", () => CaptureAsync(ct), ct)) return State();
      var sent = await StepAsync("send", () => FlushAsync(ct), ct);
      // 21 Nov: batched kinds (project folders) go batch by batch in this round while their queue empties; the feed is
      // read every 32 batches, so other devices' changes never wait for a long first upload.
      for (var batch = 1; sent && client.Backoff.MaySend && MoreBatches(); batch++)
      {
        if (batch % 32 == 0) await StepAsync("fetch", () => PullAsync(ct), ct);
        var added = 0;
        if (!await StepAsync("capture", async () => added = await CaptureAsync(ct), ct) || added == 0) break;
        sent = await StepAsync("send", () => FlushAsync(ct), ct);
      }
      if (client.Backoff.MaySend && await StepAsync("fetch", () => PullAsync(ct), ct))
      {
        var ready = false;
        if (Feed.ReachedEnd) foreach (var owner in owners)
          if (!Ledger.Deferred.Any(r => r.Domains.Intersect(owner.Domains).Any())) ready |= owner.FeedRead();
        if (ready && await StepAsync("capture", () => CaptureAsync(ct), ct)) await StepAsync("send", () => FlushAsync(ct), ct);
      }
      await PublishSpaceNamesAsync(ct);
      return State();
    }
    finally
    {
      Feed.MaximumPagesPerPull = int.MaxValue;
      if (SecretsFeed is { } secretsFeed) secretsFeed.MaximumPagesPerPull = int.MaxValue;
      busy.Release();
      if (!ct.IsCancellationRequested && client.Backoff.MaySend && lastFailure is null
        && (Feed.CatchUpPending || SecretsFeed?.CatchUpPending == true || sendSlicePending || kindSlicePending || spaceUpload is not null || spaceHistoryPending)) WorkReady?.Invoke();
    }
  }
  /// The person trusted devices in this PC's window: their waiting packs are released now, in their original order.
  public async Task ReleaseHeldAsync(IReadOnlyCollection<string> deviceIds, CancellationToken ct)
  {
    if (!HasKinds) return;
    await busy.WaitAsync(ct);
    try { await StepAsync("release", () => Feed.ReleaseHeldAsync(deviceIds, ct), ct); }
    finally { busy.Release(); }
  }

  private async Task<bool> StepAsync(string what, Func<Task> step, CancellationToken ct)
  {
    try { await step(); return true; }
    catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw; }
    catch (Exception error)
    {
      var kind = CloudRefusal.Classify(error);
      lastFailure = Reason(kind, error);
      log("cloud sync: " + what + " failed: " + CloudRefusal.Word(kind));
      return false;
    }
  }
  private static string Reason(CloudRefusalKind kind, Exception error) => kind switch
  {
    CloudRefusalKind.Account => "sign in to Cloud again",
    CloudRefusalKind.Budget => "Cloud's daily allowance; it resumes by itself",
    CloudRefusalKind.Gate => "Cloud is not on for this account",
    CloudRefusalKind.ClockSkew => "check this PC's date and time",
    CloudRefusalKind.Transient => "Cloud cannot be reached; retrying",
    _ => error is CloudFailure { Code: "unavailable" } ? "the memory key is not available yet" : "Cloud refused a step; retrying later"
  };

  // ---- Capture ----

  /// Every owner's new records into the queue; answers how many were added. A batched kind whose queue still holds a
  /// batch is not asked (21 Nov: its records wait in its own journal, not in this one file).
  public async Task<int> CaptureAsync(CancellationToken ct)
  {
    var added = 0;
    foreach (var owner in owners.Concat(secretOwners))
    {
      if (owner.CaptureBytes is { } cap && store.QueuedBytes(owner.Domains) >= cap) continue;
      if (!captures.TryGetValue(owner, out var job))
      {
        var stop = CancellationTokenSource.CreateLinkedTokenSource(ct, lifetime.Token);
        job = Task.Run(async () =>
        {
          var token = stop.Token;
          var entered = false;
          try
          {
            await ownerGates[owner].WaitAsync(token); entered = true;
            var captured = await owner.CaptureAsync(client.ServiceNow, token);
            token.ThrowIfCancellationRequested();
            var count = 0;
            if (captured.Operations.Count > 0)
            {
              if (captured.Operations.Any(o => !owner.Domains.Contains(o.Domain) || o.OriginDevice != deviceId)) throw new CloudFailure("invalid_request");
              if (secretOwners.Contains(owner)) CheckSecretRecords(captured.Operations);
              count = store.Enqueue(captured.Operations);
            }
            captured.Commit();
            return count;
          }
          finally { if (entered) ownerGates[owner].Release(); stop.Dispose(); }
        }, CancellationToken.None);
        captures[owner] = job;
        _ = TrackWorkAsync(job);
      }
      try { await WaitForOwnerAsync(job, ct); added += await job; }
      catch (TimeoutException) { _ = NotifyReadyAsync(job); continue; } // collect this exact capture next turn
      catch { captures.TryRemove(owner, out _); throw; }
      captures.TryRemove(owner, out _);
    }
    return added;
  }
  private bool MoreBatches() => owners.Any(o => o.CaptureBytes is { } cap && o.MoreToCapture && store.QueuedBytes(o.Domains) < cap);
  private static bool IsFileTraffic(CloudOutboxRow row) => row.Operation.Source is var source
    && (source.Offset is not null || source.SourceId.StartsWith("files/", StringComparison.Ordinal) || source.RecordId.StartsWith("file/", StringComparison.Ordinal));

  // ---- Send ----

  /// Seals queued records into packs (one kind per pack, at most 256 records and 240 000 plain bytes), signs and sends
  /// them. A pack is saved before its first send, so a crash resends the same signed bytes. A pack the service refuses
  /// for good is split (each record alone) or, alone, parked; three refusals in a row stop sending for a timed wait.
  public async Task FlushAsync(CancellationToken ct)
  {
    if (store.GetLong("sendStoppedUntil") > now()) return;
    var refusedInARow = store.GetLong("sendStopStreak") > 0 ? 2 : 0;
    // Saved passwords go only while this PC holds the confirmed key of the Cloud's generation; what was sealed under
    // an older one is retired first (it could not be opened any more). Memory never waits for them.
    var secretsEpoch = SecretsEpochForSending();
    var packOps = MaximumPackOps;
    sendSlicePending = false;
    var committed = 0;
    var confirmations = new Queue<(CloudSealedSegment Segment, CloudCommitReceipt Receipt, Task Check)>();
    var checking = new HashSet<string>(StringComparer.Ordinal);
    async Task ConfirmFirstAsync()
    {
      var next = confirmations.Peek();
      await next.Check;
      store.Acknowledge(next.Segment.Descriptor.SegmentId, next.Receipt.Seq);
      confirmations.Dequeue(); checking.Remove(next.Segment.Descriptor.SegmentId);
      knownHead = Math.Max(knownHead, next.Receipt.HeadSeq);
    }
    try
    {
    while (true)
    {
      ct.ThrowIfCancellationRequested();
      if (confirmations.Count >= 4) await ConfirmFirstAsync();
      if (committed >= 32)
      {
        while (confirmations.Count > 0) await ConfirmFirstAsync();
        sendSlicePending = store.Pending(now()).Any(r => !secretDomains.Contains(r.Domain) || secretsEpoch > 0)
          || store.Unacknowledged(s => s.Descriptor.StorageClass == "brain" || secretsEpoch > 0 && s.Descriptor.KeyEpoch == secretsEpoch) is not null;
        return;
      }
      if (store.Unacknowledged(s => !checking.Contains(s.Descriptor.SegmentId) && (s.Descriptor.StorageClass == "brain" || secretsEpoch > 0 && s.Descriptor.KeyEpoch == secretsEpoch)) is { } segment)
      {
        CloudCommitReceipt receipt;
        var firstSend = !segment.SentOnce;
        if (firstSend) store.MarkSentOnce(segment.Descriptor.SegmentId);
        var sentAt = now();
        try { receipt = await client.CommitAsync(segment.Descriptor, segment.Ciphertext, ct); }
        catch (CloudFailure locked) when (segment.Descriptor.StorageClass == "secrets" && CloudRefusal.Classify(locked, packScoped: true) == CloudRefusalKind.SecretsLocked)
        {
          // This PC is not approved for saved passwords right now: they wait; memory goes on.
          secretsEpoch = 0;
          continue;
        }
        catch (CloudFailure refused) when (CloudRefusal.Classify(refused, packScoped: true) == CloudRefusalKind.PackOnly)
        {
          store.RetireSegment(segment.Descriptor.SegmentId);
          if (++refusedInARow >= 3)
          {
            var streak = (int)Math.Min(store.GetLong("sendStopStreak") + 1, 64);
            store.SetLong("sendStopStreak", streak);
            store.SetLong("sendStoppedUntil", now() + Math.Min(21_600_000, 60_000L << Math.Min(streak - 1, 20)));
            throw;
          }
          if (segment.OpIds.Count > 1) store.MarkAlone(segment.OpIds);
          else store.Park(segment.OpIds[0], "The service refused this edit (" + refused.Code + "); it is kept here and retried later.", now());
          continue;
        }
        // The service's commit time teaches its clock, from a pack's FIRST send only (a retried commit returns the
        // first commit's old time).
        if (firstSend && client.ServiceOffset is null) store.SetLong("signingClockOffset", receipt.CommittedAt - (sentAt + Math.Max(0, now() - sentAt) / 2));
        // The service checked the bytes against the signed hash before it answered (feed.ts commit); the feed's own
        // listing at the receipt's position must name this very pack.
        var check = VerifyReceiptAsync(segment, receipt, ct);
        confirmations.Enqueue((segment, receipt, check)); checking.Add(segment.Descriptor.SegmentId); committed++;
        refusedInARow = 0;
        store.SetLong("sendStopStreak", null); store.SetLong("sendStoppedUntil", null);
        continue;
      }
      var pending = store.Pending(now()).Where(r => !secretDomains.Contains(r.Domain) || secretsEpoch > 0).ToArray();
      if (pending.Length == 0)
      {
        if (confirmations.Count == 0) return;
        await ConfirmFirstAsync(); continue;
      }
      var ordinary = pending.FirstOrDefault(r => !IsFileTraffic(r));
      var project = pending.FirstOrDefault(r => r.Domain == CloudProjectFoldersRules.Domain);
      var otherFile = pending.FirstOrDefault(r => r.Domain != CloudProjectFoldersRules.Domain);
      var first = ordinary ?? (projectFileTurn ? project ?? otherFile : otherFile ?? project)!;
      var filePart = IsFileTraffic(first);
      var batch = new List<CloudOperation>(); var bytes = 2;
      if (first.Bytes.Length + 2 > MaximumPackPlainBytes) { store.Park(first.OpId, "This edit is larger than one upload can carry; it is kept here.", now()); continue; }
      foreach (var row in pending.Where(r => r.Domain == first.Domain && IsFileTraffic(r) == filePart))
      {
        if (batch.Count >= packOps || first.Alone && batch.Count > 0 || batch.Count > 0 && row.Alone) break;
        var added = row.Bytes.Length + (batch.Count == 0 ? 0 : 1);
        if (bytes + added > MaximumPackPlainBytes) break;
        batch.Add(row.Operation); bytes += added;
      }
      var plain = CloudPackFormat.Encode(batch);
      if (plain.Length != bytes) throw new CloudFailure("unsupported_format");
      var id = CloudBytes.NewTransportId();
      var storageClass = "brain"; var purpose = "brain"; int epoch; CloudContentEnvelope envelope;
      if (secretDomains.Contains(first.Domain))
      {
        storageClass = "secrets"; epoch = secretsEpoch; purpose = SecretsPackPurpose(batch);
        envelope = secrets!.Content.Seal(plain, id, purpose, epoch, "gzip");
      }
      else
      {
        (epoch, var key) = await KeyAsync(null, ct);
        envelope = CloudBrainContent.Seal(plain, id, "brain", epoch, "gzip", subject, key);
        // Fast gzip on some runtimes barely compresses base64 file pieces. Before cutting a safe fifth piece,
        // try the same standard gzip envelope at normal compression. Decoded records and wire format are identical.
        if (envelope.Canonical().Length > CloudFeedClient.MaximumSegmentBytes)
          envelope = SealDenseBrainPack(plain, id, epoch, key);
      }
      var sealedBytes = envelope.Canonical();
      if (sealedBytes.Length > CloudFeedClient.MaximumSegmentBytes)
      {
        // Envelope/base64 overhead is checked against the unchanged service bound, including incompressible input.
        if (batch.Count == 1) { store.Park(first.OpId, "This edit is larger than one upload can carry; it is kept here.", now()); packOps = MaximumPackOps; }
        else packOps = batch.Count - 1;
        continue;
      }
      var unsigned = new CloudSegmentDescriptor(id, CloudBytes.NewTransportId(), storageClass, purpose, [first.Domain], epoch, CloudBytes.Sha256Hex(sealedBytes),
        sealedBytes.Length, batch.Count, CloudPackFormat.Name, "");
      var signature = sign(unsigned.SigningBytes(subject));
      if (signature.Length != 64) throw new CloudFailure("invalid_request");
      store.SaveSegment(new(unsigned with { Signature = CloudBytes.Base64Url(signature) }, sealedBytes, batch.Select(o => o.OpId).ToArray()));
      if (filePart) projectFileTurn = first.Domain != CloudProjectFoldersRules.Domain;
      packOps = MaximumPackOps;
    }
    }
    finally
    {
      // All outstanding reads are observed; a failed round leaves their exact signed packs durable for retry.
      try { await Task.WhenAll(confirmations.Select(c => c.Check)); }
      catch (Exception error) when (error is not OutOfMemoryException) { log("cloud sync: upload receipt read will be retried"); }
    }
  }
  private CloudContentEnvelope SealDenseBrainPack(byte[] plain, string id, int epoch, byte[] rootKey)
  {
    using var output = new MemoryStream();
    using (var gzip = new System.IO.Compression.GZipStream(output, System.IO.Compression.CompressionLevel.Optimal, leaveOpen: true)) gzip.Write(plain);
    var zipped = output.ToArray();
    var compressed = zipped.Length < plain.Length;
    var template = new CloudContentEnvelope(1, CloudContentEnvelope.SuiteName, "brain", "brain", epoch, id,
      compressed ? "gzip" : "identity", plain.Length, "", "", "");
    var nonce = RandomNumberGenerator.GetBytes(12);
    var key = CloudContentCrypto.ObjectKey(rootKey, id, "brain", epoch);
    try
    {
      var (ciphertext, tag) = CloudContentCrypto.Seal(compressed ? zipped : plain, key, nonce, CloudContentCrypto.Aad(template, subject));
      return template with { Nonce = CloudBytes.Base64Url(nonce), Ciphertext = CloudBytes.Base64Url(ciphertext), Tag = CloudBytes.Base64Url(tag) };
    }
    finally { CryptographicOperations.ZeroMemory(key); }
  }
  private async Task VerifyReceiptAsync(CloudSealedSegment segment, CloudCommitReceipt receipt, CancellationToken ct)
  {
    var check = await client.ChangesAsync(receipt.Seq - 1, 1, ct);
    if (check.Segments.FirstOrDefault() is not { } listed || listed.Seq != receipt.Seq || listed.SegmentId != segment.Descriptor.SegmentId
      || listed.Sha256 != segment.Descriptor.Sha256) throw new CloudFailure("checksum_mismatch");
  }

  /// The account's memory key for an epoch (null: current). Kept in memory only.
  private async Task<(int Epoch, byte[] Key)> KeyAsync(int? epoch, CancellationToken ct)
  {
    if (epoch is { } wanted && keys.TryGetValue(wanted, out var known)) return (wanted, known);
    if (epoch is null && store.GetLong("brainEpoch") is > 0 and var current && keys.TryGetValue((int)current, out var held)) return ((int)current, held);
    var (answered, key) = await client.BrainKeyAsync(epoch, ct);
    if (lifetime.IsCancellationRequested) { CryptographicOperations.ZeroMemory(key); throw new OperationCanceledException(lifetime.Token); }
    keys[answered] = key;
    if (epoch is null) store.SetLong("brainEpoch", answered);
    return (answered, key);
  }
  /// Sign-out: forget the keys held in memory.
  public void Forget()
  {
    if (Interlocked.Exchange(ref forgotten, 1) != 0) return;
    lifetime.Cancel();
    foreach (var key in keys.Values) CryptographicOperations.ZeroMemory(key);
    keys.Clear(); secrets?.Lane?.Seal();
    _ = DisposeOwnersAfterWorkAsync();
  }
  private async Task DisposeOwnersAfterWorkAsync()
  {
    try { await Task.WhenAll(outstanding.Keys); }
    catch (Exception error) when (error is not OutOfMemoryException) { /* Collectors report failed work; shutdown still disposes its watchers. */ }
    foreach (var owner in owners.Concat(secretOwners).OfType<IDisposable>()) owner.Dispose();
  }

  // ---- Receive ----

  public async Task PullAsync(CancellationToken ct)
  {
    // The switch: a first upload that sits in slot 1 (the only slot the service gives one) is passed over, never
    // imported, so it cannot stall this PC at position 0.
    // With no memory kind here (saved passwords alone) the memory feed is not consumed: its position stays.
    if (adapters.Count > 0 && Ledger.Cursor == 0)
    {
      var peek = await client.ChangesAsync(0, 1, ct);
      knownHead = Math.Max(knownHead, peek.HeadSeq);
      if (peek.Segments.FirstOrDefault()?.Seq == 2 || peek.Segments.Count == 0 && !peek.HasMore && peek.HeadSeq == 1)
      {
        var checkpoint = await client.CheckpointAsync(ct) ?? throw new CloudFailure("invalid_request");
        store.Set("ignoredFirstUpload", checkpoint.CheckpointId);
        Ledger.Refuse(1, null, FirstUploadPassedOver, 1);
      }
    }
    if (adapters.Count > 0)
    {
      await Feed.PullAsync(ct);
      await RetryKindWaitingAsync(ct);
    }
    await PullSecretsAsync(ct);
    await ReportSettledAsync(ct);
  }
  /// A parked unreadable pack has been fetched, but not applied. Never advertise a position past it as settled.
  private async Task ReportSettledAsync(CancellationToken ct)
  {
    static ulong Settled(CloudFeedLedger ledger) => ledger.Deferred.FirstOrDefault() is { } first ? Math.Min(ledger.Cursor, first.Seq - 1) : ledger.Cursor;
    var reported = (ulong)store.GetLong("reportedSeq"); var reportedSecrets = (ulong)store.GetLong("reportedSecretsSeq");
    var cursor = adapters.Count > 0 ? Settled(Ledger) : reported;
    var secretsCursor = SecretsFeed is { } secretFeed ? Settled(secretFeed.Ledger) : 0;
    if (WaitingSecretSequences is { Count: > 0 } waitingSecrets) secretsCursor = Math.Min(secretsCursor, waitingSecrets.Min() - 1);
    if (cursor <= reported && secretsCursor <= reportedSecrets) return;
    try
    {
      await client.AppliedAsync(cursor, Math.Max(secretsCursor, reportedSecrets), null, ct);
      store.SetLong("reportedSeq", (long)cursor); store.SetLong("reportedSecretsSeq", (long)Math.Max(secretsCursor, reportedSecrets));
    }
    catch (CloudFailure locked) when (CloudRefusal.Classify(locked) == CloudRefusalKind.SecretsLocked)
    {
      if (cursor <= reported) return;
      try { await client.AppliedAsync(cursor, reportedSecrets, null, ct); store.SetLong("reportedSeq", (long)cursor); }
      catch (CloudFailure) { /* The same settled position is retried at the next round. */ }
    }
  }

  /// The judged loop's feed: pages from the service, their one-minute links kept for the sink. Entries of the other
  /// storage class are noted (they are saved passwords, read by their own position) so the page does not count them.
  private sealed class LinkedFeed(CloudSyncEngine engine) : ICloudFeed
  {
    public async Task<IReadOnlyList<CloudFeedEntry>> ChangesAsync(ulong after, int limit, CancellationToken ct)
    {
      var page = await engine.client.ChangesAsync(after, Math.Min(limit, CloudFeedClient.FeedPageLimit), ct);
      engine.knownHead = Math.Max(engine.knownHead, page.HeadSeq);
      foreach (var entry in page.Segments)
      {
        engine.links[entry.Seq] = entry;
        if (entry.StorageClass != "brain") engine.store.NoteOtherClass(entry.Seq);
      }
      if (engine.links.Count > 4 * CloudFeedClient.FeedPageLimit)
        foreach (var old in engine.links.Keys.Where(k => k + 2 * CloudFeedClient.FeedPageLimit < after).ToArray()) engine.links.TryRemove(old, out _);
      return page.Segments.Select(e => e.ToFeedEntry()).ToArray();
    }
  }

  private sealed class Sink(CloudSyncEngine engine) : ICloudPackSink
  {
    public Task ApplyAsync(CloudFeedEntry entry, CloudSegmentDescriptor descriptor, string signer, bool late, CancellationToken ct) =>
      engine.ApplyPackAsync(entry, descriptor, signer, late, ct, kindsChecked: false);
  }

  private async Task ApplyPackAsync(CloudFeedEntry entry, CloudSegmentDescriptor descriptor, string signer, bool late, CancellationToken ct, bool kindsChecked)
  {
    if (!placements.TryGetValue(entry.Seq, out var job))
    {
      var gates = owners.Where(o => o.Domains.Intersect(descriptor.Domains).Any()).Select(o => ownerGates[o]).ToArray();
      var stop = CancellationTokenSource.CreateLinkedTokenSource(ct, lifetime.Token);
      job = Task.Run(async () =>
      {
        var token = stop.Token;
        var held = new List<SemaphoreSlim>();
        try
        {
          foreach (var gate in gates) { await gate.WaitAsync(token); held.Add(gate); }
          token.ThrowIfCancellationRequested();
          if (Feed.Judge(entry) is not CloudPackVerdict.Apply current || current.Signer != signer || current.Descriptor.SegmentId != descriptor.SegmentId
            || current.Descriptor.Sha256 != descriptor.Sha256) throw new CloudFailure("owner_busy", retryable: true);
          await ApplyPackCoreAsync(entry, descriptor, signer, late, token, kindsChecked);
        }
        finally { foreach (var gate in held) gate.Release(); stop.Dispose(); }
      }, CancellationToken.None);
      placements[entry.Seq] = job;
      _ = TrackWorkAsync(job);
    }
    try { await WaitForOwnerAsync(job, ct); }
    catch (TimeoutException) { _ = NotifyReadyAsync(job); throw new CloudFailure("owner_busy", retryable: true); }
    catch { placements.TryRemove(entry.Seq, out _); throw; }
    placements.TryRemove(entry.Seq, out _);
  }
  // Owner work and ledger retries share the engine's clock. A frozen fixture clock must not turn
  // thread-pool contention into an owner timeout. Production supplies the ordinary real clock.
  private async Task WaitForOwnerAsync(Task job, CancellationToken ct)
  {
    var started = now();
    while (true)
    {
      var remaining = (long)OwnerSlice.TotalMilliseconds - (now() - started);
      if (remaining <= 0 && !job.IsCompleted) throw new TimeoutException();
      try { await job.WaitAsync(TimeSpan.FromMilliseconds(Math.Clamp(remaining, 1, (long)OwnerSlice.TotalMilliseconds)), ct); return; }
      catch (TimeoutException)
      {
        if (job.IsCompleted) { await job; return; } // Preserve an owner's own TimeoutException, including a completion race.
      }
    }
  }

  private async Task NotifyReadyAsync(Task job)
  {
    if (!notifications.TryAdd(job, 0)) return;
    try { await job; }
    catch (Exception error) when (error is not OutOfMemoryException) { /* The collecting sync step reports the failure. */ }
    try { WorkReady?.Invoke(); }
    catch (Exception error) when (error is not OutOfMemoryException) { log("cloud sync: work-ready notice failed"); }
    finally { notifications.TryRemove(job, out _); }
  }
  private async Task TrackWorkAsync(Task job)
  {
    outstanding.TryAdd(job, 0);
    try { await job; }
    catch (Exception error) when (error is not OutOfMemoryException) { /* The collecting step reports the failed task. */ }
    finally { outstanding.TryRemove(job, out _); }
  }

  private async Task ApplyPackCoreAsync(CloudFeedEntry entry, CloudSegmentDescriptor descriptor, string signer, bool late, CancellationToken ct, bool kindsChecked)
  {
    // N2: a trusted pack of a kind this PC does not take WAITS (nothing downloaded), kept by position, applied as a
    // late arrival once every kind it names is taken here. It stops nothing.
    // Saved-password domains travel only in saved-password packs (sealed with the saved-passwords key).
    if (descriptor.Domains.Any(secretDomains.Contains)) throw new CloudFailure("unsupported_format");
    if (!kindsChecked && descriptor.Domains.Any(d => !adapters.ContainsKey(d)))
    {
      store.WaitForKind(new(entry.Seq, signer, descriptor.Domains));
      return;
    }
    if (descriptor.Purpose != "brain" || descriptor.Domains.Count == 0 || descriptor.KeyEpoch <= 0 || descriptor.Bytes is <= 0 or > CloudFeedClient.MaximumSegmentBytes
      || descriptor.OpCount is < 1 or > MaximumPackOps || descriptor.Format != CloudPackFormat.Name) throw new CloudFailure("unsupported_format");
    // This PC's own pack, acknowledged at this very position: every record in it is this PC's own and was marked
    // applied when it was queued, so there is nothing to download or apply (its sealed bytes were let go).
    if (store.Segment(descriptor.SegmentId) is { ReceiptSeq: { } ownSeq, Ciphertext.Length: 0 } released && ownSeq == entry.Seq
      && released.Descriptor.Sha256 == descriptor.Sha256 && released.OpIds.All(store.IsApplied)) return;
    var bytes = await PackBytesAsync(entry, descriptor, ct);
    if (bytes.LongLength != descriptor.Bytes || CloudBytes.Sha256Hex(bytes) != descriptor.Sha256) throw new CloudFailure("checksum_mismatch");
    CloudContentEnvelope envelope;
    try { envelope = CloudContentEnvelope.Parse(bytes); } catch (CloudFailure) { throw new CloudFailure("unsupported_format"); }
    if (envelope.BlobId != descriptor.SegmentId || envelope.Epoch != descriptor.KeyEpoch || envelope.StorageClass != entry.StorageClass || envelope.Purpose != descriptor.Purpose)
      throw new CloudFailure("checksum_mismatch");
    var (_, key) = await KeyAsync(descriptor.KeyEpoch, ct);
    var operations = CloudPackFormat.Decode(CloudBrainContent.Open(envelope, subject, key));
    if (operations.Count != descriptor.OpCount || !operations.Select(o => o.Domain).ToHashSet().SetEquals(descriptor.Domains)
      || operations.Any(o => !adapters.ContainsKey(o.Domain))) throw new CloudFailure("checksum_mismatch");
    var origin = new CloudImportOrigin(signer, entry.Seq, entry.CreatedAt, late);
    var done = new List<string>();
    var touched = new List<ICloudSyncAdapter>();
    foreach (var op in operations)
    {
      if (store.IsApplied(op.OpId)) continue;
      // Mac X1(b), 13 Nov: a record its owner refuses for good (an id already used for other content, a record that
      // does not hold together) is noted and passed over; the rest of the pack applies and the feed moves on. The same
      // content arriving again is not a refusal: the owner takes it as already present.
      var owner = adapters[op.Domain];
      if (!touched.Contains(owner)) touched.Add(owner);
      try { await owner.ApplyAsync(op, origin, ct); }
      catch (CloudFailure refused) when (refused.Code is "id_reused" or "invalid_request")
      {
        store.Set(RefusedRecordPrefix + op.OpId, refused.Code);
        log("cloud sync: a record was refused: " + refused.Code);
      }
      done.Add(op.OpId);
    }
    foreach (var owner in touched) await owner.SettleAsync(ct);
    store.MarkApplied(done);
    store.NoteReceivedPack(descriptor, entry.Seq, operations.Select(operation => operation.OpId).ToArray());
  }

  /// A pack this PC sent and the service acknowledged at this very position is not downloaded again.
  private async Task<byte[]> PackBytesAsync(CloudFeedEntry entry, CloudSegmentDescriptor descriptor, CancellationToken ct)
  {
    if (store.Segment(descriptor.SegmentId) is { ReceiptSeq: { } seq } own && seq == entry.Seq && own.Descriptor.Sha256 == descriptor.Sha256 && own.Ciphertext.Length > 0) return own.Ciphertext;
    if (!links.TryGetValue(entry.Seq, out var link) || link.GetUrl is null || link.SegmentId != descriptor.SegmentId) link = await RenewAsync(entry, descriptor, ct);
    try { return await client.DownloadAsync(link.GetUrl!, CloudFeedClient.MaximumSegmentBytes, ct); }
    catch (CloudFailure expired) when (expired.Code == "read_expired")
    {
      link = await RenewAsync(entry, descriptor, ct);
      return await client.DownloadAsync(link.GetUrl!, CloudFeedClient.MaximumSegmentBytes, ct);
    }
  }
  private async Task<CloudChangeEntry> RenewAsync(CloudFeedEntry entry, CloudSegmentDescriptor descriptor, CancellationToken ct)
  {
    var page = await client.ChangesAsync(entry.Seq - 1, CloudFeedClient.FeedPageLimit, ct);
    foreach (var fresh in page.Segments) links[fresh.Seq] = fresh;
    if (!links.TryGetValue(entry.Seq, out var renewed) || renewed.SegmentId != descriptor.SegmentId || renewed.Sha256 != descriptor.Sha256 || renewed.GetUrl is null)
      throw new CloudFailure("checksum_mismatch");
    return renewed;
  }

  /// Packs that waited for a kind now taken here are judged again under the stored key and applied, late, in order.
  private async Task RetryKindWaitingAsync(CancellationToken ct)
  {
    var limit = Feed.MaximumPagesPerPull > int.MaxValue / CloudJudgedFeed.PageLimit ? int.MaxValue : Feed.MaximumPagesPerPull * CloudJudgedFeed.PageLimit;
    var after = limit == int.MaxValue ? 0UL : (ulong)Math.Max(0, store.GetLong("kindRetryAfter"));
    var ready = store.KindWaiting.Where(row => row.Seq > after && row.Domains.All(adapters.ContainsKey)
      && (trust.TrustedSigningKey(row.DeviceId) is not null || trust.HistoricalSigningKey(row.DeviceId) is not null))
      .Take(limit + (limit == int.MaxValue ? 0 : 1)).ToArray();
    kindSlicePending = ready.Length > limit;
    // A bounded pass also advances past unchanged trust/time waits. It never retries the same first page in a loop.
    if (limit != int.MaxValue) store.SetLong("kindRetryAfter", kindSlicePending ? (long)ready[limit - 1].Seq : null);
    foreach (var row in ready.Take(limit))
    {
      var page = await client.ChangesAsync(row.Seq - 1, 1, ct);
      if (page.Segments.FirstOrDefault() is not { } entry || entry.Seq != row.Seq) throw new CloudFailure("invalid_response");
      links[entry.Seq] = entry;
      switch (Feed.Judge(entry.ToFeedEntry()))
      {
        case CloudPackVerdict.Apply apply:
          try
          {
            await ApplyPackAsync(entry.ToFeedEntry(), apply.Descriptor, apply.Signer, late: true, ct, kindsChecked: true);
            store.KindTaken(row.Seq);
          }
          catch (CloudFailure wait) when (wait.Code == "owner_busy") { /* This position stays queued for the owner's completion wake. */ }
          break;
        case CloudPackVerdict.Refused refused:
          Ledger.Refuse(row.Seq, row.DeviceId, refused.Reason, null);
          store.KindTaken(row.Seq);
          break;
        default: break; // Trust was withdrawn meanwhile: it goes on waiting.
      }
    }
  }

  // ---- State for the page ----

  public CloudSyncState State()
  {
    if (!HasKinds) return CloudSyncState.Idle;
    var sending = store.LogicalQueuedCount;
    var cursor = Ledger.Cursor;
    var receiving = knownHead > cursor ? (int)Math.Min(int.MaxValue, knownHead - cursor) : 0;
    var held = Ledger.Held;
    var refused = Ledger.Refused.Count(r => r.Reason != FirstUploadPassedOver && !store.IsOtherClass(r.Seq));
    var waiting = store.KindWaiting.Count;
    var parked = store.Parked.Count;
    var heldPacks = held.Sum(h => h.Packs);
    string? reason = null;
    var needsAction = false;
    if (!client.Backoff.MaySend || lastFailure is not null)
    {
      needsAction = client.Backoff.Blocked is "auth" or "gate" or "remote" || lastFailure is "sign in to Cloud again" or "Cloud is not on for this account";
      reason = client.Backoff.Blocked switch
      {
        "auth" => "sign in to Cloud again",
        "budget" => "Cloud's daily allowance; it resumes by itself",
        "rate" => "Cloud asked to slow down; it resumes by itself",
        "gate" => "Cloud is not on for this account",
        "remote" => "Cloud refused a step; press Try again",
        "network" => "Cloud cannot be reached; it retries when the network returns",
        _ => lastFailure ?? "retrying shortly"
      };
    }
    else if (store.GetLong("sendStoppedUntil") > now()) reason = "Cloud refused three uploads in a row; sending resumes by itself";
    else if (heldPacks > 0) { reason = heldPacks.ToString(CultureInfo.InvariantCulture) + " changes from devices this PC does not trust yet"; needsAction = true; }
    else if (WaitingSecretRecords().Members.Count > 0) reason = "Some saved items are waiting for a retry; other changes continue syncing";
    else if (Ledger.Deferred.Count > 0 || SecretsFeed?.Ledger.Deferred.Count > 0) reason = "Some changes are waiting for a retry; other changes continue syncing";
    else if (captures.Count > 0 || placements.Count > 0) reason = "Preparing your changes; syncing continues automatically";
    else if (waiting > 0) reason = "Some saved changes are waiting for a kind this PC does not read yet";
    else if (parked > 0) reason = "Some changes are kept here and will be retried automatically";
    if (reason is not null) return new(CloudSyncPhase.Waiting, sending, receiving, reason, heldPacks, held.Count, refused, waiting, parked, needsAction);
    if (sending > 0) return new(CloudSyncPhase.Sending, sending, receiving, null, heldPacks, held.Count, refused, waiting, parked);
    if (receiving > 0) return new(CloudSyncPhase.Receiving, sending, receiving, null, heldPacks, held.Count, refused, waiting, parked);
    return new(CloudSyncPhase.Level, 0, 0, null, heldPacks, held.Count, refused, waiting, parked);
  }
}
