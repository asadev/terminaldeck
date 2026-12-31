using System.Globalization;
using System.Text;

namespace TerminalDeck.Core.Cloud;

// W3 sync store (the Mac's CloudSyncStore.swift / sync.sqlite): the outbox, the sealed packs waiting for their receipt,
// the ops already applied here, packs waiting for a kind this PC does not take yet, the feed ledger's slot and small
// metadata (request ids, back-off, clock correction).
//
// DECISION (W3, 13 Nov): no SQLite. The Windows solution has no database provider (its stores are JSON files written
// by atomic replace, Storage/StateStore.cs), and adding one means native e_sqlite3 binaries in the WinUI package. The
// store is therefore one canonical JSON document per account folder, written whole by write-temp, flush-to-disk,
// rename on every change: after a crash the file is either the old or the new state, never a mix. A failed write
// reloads the last saved state, so memory and disk never disagree. The feed ledger keeps its own file (its slot).
//
// Idempotent apply: an op id is recorded as applied only AFTER its record was written; a crash in between applies the
// same op again, and every adapter's apply is a no-op for an op it already holds (same op id, same bytes).

/// Atomic file slot (write temp, flush to disk, replace). Read returns null when nothing was saved.
public sealed class CloudFileSlot(string path, bool hiddenTemporary = false) : ICloudLedgerSlot, ICloudTrustSlot
{
  public string Path { get; } = path;
  public byte[]? Read() => File.Exists(Path) ? File.ReadAllBytes(Path) : null;
  public void Write(byte[] bytes)
  {
    Directory.CreateDirectory(System.IO.Path.GetDirectoryName(Path)!);
    var temporary = hiddenTemporary
      ? System.IO.Path.Combine(System.IO.Path.GetDirectoryName(Path)!, ".cloud-" + Guid.NewGuid().ToString("N") + ".tmp")
      : Path + "." + Guid.NewGuid().ToString("N") + ".tmp";
    try
    {
      using (var file = new FileStream(temporary, FileMode.CreateNew, FileAccess.Write, FileShare.None))
      {
        file.Write(bytes);
        file.Flush(flushToDisk: true);
      }
      File.Move(temporary, Path, overwrite: true);
    }
    finally { if (File.Exists(temporary)) File.Delete(temporary); }
  }
}

public enum CloudOutboxState { Queued, Sealed, Sent, Parked, Retired }
public sealed record CloudOutboxRow(string OpId, string Domain, byte[] Bytes, CloudOutboxState State, string? Reason = null, bool Alone = false, long ParkedUntil = 0, int ParkedAttempts = 0)
{
  private readonly object decodeGate = new();
  private CloudOperation? decoded;
  private byte[]? decodedBytes;
  public CloudOperation Operation
  {
    get
    {
      lock (decodeGate)
      {
        if (decoded is not null && decodedBytes is not null && Bytes.AsSpan().SequenceEqual(decodedBytes)) return decoded;
        // Parse and retain the same snapshot: another reader can never see a decoded value paired with other bytes.
        var snapshot = Bytes.ToArray();
        var operation = CloudOperation.FromJson(CloudJson.Parse(snapshot));
        decodedBytes = snapshot; decoded = operation;
        return operation;
      }
    }
  }
}
public sealed record CloudSealedSegment(CloudSegmentDescriptor Descriptor, byte[] Ciphertext, IReadOnlyList<string> OpIds, ulong? ReceiptSeq = null, bool Retired = false, bool SentOnce = false);
public sealed record CloudKindWaiting(ulong Seq, string DeviceId, IReadOnlyList<string> Domains);

public sealed partial class CloudSyncStore : ICloudSyncMetadata
{
  private readonly ICloudLedgerSlot slot;
  private readonly object gate = new();
  private Dictionary<string, string> metadata = new(StringComparer.Ordinal);
  private List<CloudOutboxRow> outbox = [];
  private List<CloudSealedSegment> segments = [];
  private HashSet<string> applied = new(StringComparer.Ordinal);
  private List<CloudKindWaiting> kindWaiting = [];
  private SortedSet<ulong> otherClass = [];
  private bool dirty;
  private readonly Dictionary<string, int> outboxAt = new(StringComparer.Ordinal);
  private readonly Dictionary<string, long> bytesByDomain = new(StringComparer.Ordinal);
  private readonly Dictionary<string, QueuedChange> changesById = new(StringComparer.Ordinal);
  private readonly Dictionary<QueuedChange, int> queuedChanges = [];
  private int queuedCount;
  private readonly record struct QueuedChange(string Domain, string Source, string Record, string Version);

  /// The feed ledger's own slot (CloudFeedLedger), beside this store.
  public ICloudLedgerSlot LedgerSlot { get; }
  public string Subject { get; }

  public CloudSyncStore(ICloudLedgerSlot slot, ICloudLedgerSlot ledgerSlot, string subject)
  {
    this.slot = slot; LedgerSlot = ledgerSlot; Subject = subject;
    Load();
  }
  /// `<account folder>/sync/state.json` and `ledger.json`. The account folder is Cloud's own, per signed-in account.
  public static CloudSyncStore InFolder(string accountFolder, string subject)
  {
    var state = new CloudFileSlot(System.IO.Path.Combine(accountFolder, "sync", "state.json"));
    // The owners advance their capture cursors only after Enqueue returns. This independent, whole queue journal is
    // flushed BEFORE the main slot, so their committed versions always have an exact replay copy, including sealed
    // pack identities and receipts. It is not a copy of the owners' current heads (older unsent versions matter).
    var journal = new CaptureJournal(new CloudFileSlot(state.Path + ".capture-journal"));
    var protectedSlot = new CaptureJournalSlot(state, journal);
    var ledger = new CloudFileSlot(System.IO.Path.Combine(accountFolder, "sync", "ledger.json"));
    try
    {
      byte[]? committed;
      try { committed = journal.Read(); }
      catch (Exception error) when (DamagedState(error))
      {
        // A valid primary can repair a damaged replay copy. If the primary is also damaged, the outer recovery
        // refuses to reset it. No unverified journal bytes are ever used as a queue.
        committed = null;
      }
      var primary = state.Read();
      if (committed is not null && (primary is null || !primary.AsSpan().SequenceEqual(committed)))
      {
        _ = new CloudSyncStore(journal, ledger, subject);
        if (primary is not null) PreserveDamagedState(state, primary);
        state.Write(committed);
      }
      var loaded = new CloudSyncStore(protectedSlot, ledger, subject);
      // Adopt a valid queue made by an older build before it can hand another committed cursor to an owner.
      if (state.Read() is { } bytes) journal.Write(bytes);
      return loaded;
    }
    catch (Exception error) when (DamagedState(error))
    {
      // Preserve every damaged primary byte before using the journal. No journal / an unreadable journal: no reset.
      if (state.Read() is { } damaged)
        PreserveDamagedState(state, damaged);
      try
      {
        if (journal.Read() is not { } bytes) throw new CloudFailure("sync_state_damaged");
        // Validate the complete account-bound state before replacing a byte of the primary.
        _ = new CloudSyncStore(journal, ledger, subject);
        state.Write(bytes);
        return new(protectedSlot, ledger, subject);
      }
      catch (Exception recovery) when (recovery is not OutOfMemoryException and not OperationCanceledException)
      { throw new CloudFailure("sync_state_damaged"); }
    }
  }

  private static bool DamagedState(Exception error) => error is FormatException or System.Text.Json.JsonException or InvalidCastException or NullReferenceException or ArgumentException or OverflowException
    || error is CloudFailure { Code: "unsupported_format" or "invalid_request" };
  private static void PreserveDamagedState(CloudFileSlot state, byte[] damaged)
  {
    var path = state.Path + ".damaged";
    if (!File.Exists(path)) new CloudFileSlot(path).Write(damaged);
    else if (!File.ReadAllBytes(path).AsSpan().SequenceEqual(damaged)) new CloudFileSlot(path + "." + Guid.NewGuid().ToString("N")).Write(damaged);
  }

  private sealed class CaptureJournal(CloudFileSlot encoded) : ICloudLedgerSlot
  {
    private static readonly byte[] Prefix = "td-sync-capture-journal-1\n"u8.ToArray();
    public byte[]? Read()
    {
      if (encoded.Read() is not { } saved) return null;
      var header = Prefix.Length + 65;
      if (saved.Length < header || !saved.AsSpan(0, Prefix.Length).SequenceEqual(Prefix) || saved[header - 1] != (byte)'\n') throw new CloudFailure("unsupported_format");
      var bytes = saved[header..];
      if (CloudBytes.Sha256Hex(bytes) != Encoding.ASCII.GetString(saved, Prefix.Length, 64)) throw new CloudFailure("invalid_request");
      return bytes;
    }
    public void Write(byte[] bytes) => encoded.Write([.. Prefix, .. Encoding.ASCII.GetBytes(CloudBytes.Sha256Hex(bytes)), (byte)'\n', .. bytes]);
  }

  private sealed class CaptureJournalSlot(CloudFileSlot primary, ICloudLedgerSlot journal) : ICloudLedgerSlot
  {
    public byte[]? Read() => primary.Read();
    public void Write(byte[] bytes) { journal.Write(bytes); primary.Write(bytes); }
  }

  private void Load()
  {
    metadata = new(StringComparer.Ordinal); outbox = []; segments = []; applied = new(StringComparer.Ordinal); kindWaiting = []; otherClass = [];
    receipts.Clear(); receiptPacks.Clear();
    dirty = false;
    outboxAt.Clear(); bytesByDomain.Clear(); changesById.Clear(); queuedChanges.Clear(); queuedCount = 0;
    if (slot.Read() is not { } bytes) return;
    if (CloudJson.Parse(bytes) is not CloudJson.Object o || o["v"]?.AsInteger != 1) throw new CloudFailure("unsupported_format");
    if (o["subject"]?.AsString != Subject) throw new CloudFailure("unsafe_configuration");
    foreach (var m in Obj(o["metadata"]).Members) metadata[m.Key] = m.Value.AsString ?? throw new CloudFailure("unsupported_format");
    foreach (var r in Arr(o["outbox"]))
      outbox.Add(new(Text(r, "opId"), Text(r, "domain"), Convert.FromBase64String(Text(r, "bytes")), Enum.Parse<CloudOutboxState>(Text(r, "state")),
        r["reason"]?.AsString, r["alone"] is CloudJson.Bool { Value: true }, r["parkedUntil"]?.AsInteger ?? 0, (int)(r["parkedAttempts"]?.AsInteger ?? 0)));
    foreach (var r in Arr(o["segments"]))
      segments.Add(new(CloudSegmentDescriptor.FromJson(r["descriptor"]!), Convert.FromBase64String(Text(r, "ciphertext")),
        Strings(r["opIds"]), r["receiptSeq"]?.AsString is { } s ? ulong.Parse(s, CultureInfo.InvariantCulture) : null,
        r["retired"] is CloudJson.Bool { Value: true }, r["sentOnce"] is CloudJson.Bool { Value: true }));
    foreach (var a in ((CloudJson.Array)o["applied"]!).Items) applied.Add(a.AsString!);
    foreach (var r in Arr(o["kindWaiting"]))
      kindWaiting.Add(new(ulong.Parse(Text(r, "seq"), CultureInfo.InvariantCulture), Text(r, "deviceId"), Strings(r["domains"])));
    foreach (var s in ((CloudJson.Array)o["otherClass"]!).Items) otherClass.Add(ulong.Parse(s.AsString!, CultureInfo.InvariantCulture));
    LoadSpaceEvidence(o["spaceEvidence"]);
    foreach (var segment in segments.Where(segment => segment.OpIds.Count == segment.Descriptor.OpCount
      && segment.OpIds.Distinct(StringComparer.Ordinal).Count() == segment.OpIds.Count))
      if (segment.ReceiptSeq is > 0 and var receipt) RecordPackReceipt(segment.Descriptor, receipt, segment.OpIds);
    for (var i = 0; i < outbox.Count; i++)
    {
      var row = outbox[i];
      if (!outboxAt.TryAdd(row.OpId, i)) throw new CloudFailure("invalid_request");
      changesById[row.OpId] = ChangeOf(row);
      CountRow(row, 1);
    }
  }
  private static string[] Strings(CloudJson? v) => (v as CloudJson.Array ?? throw new CloudFailure("unsupported_format")).Items.Select(i => i.AsString ?? throw new CloudFailure("unsupported_format")).ToArray();
  private static CloudJson.Object Obj(CloudJson? v) => v as CloudJson.Object ?? throw new CloudFailure("unsupported_format");
  private static IEnumerable<CloudJson.Object> Arr(CloudJson? v) => (v as CloudJson.Array ?? throw new CloudFailure("unsupported_format")).Items.Select(Obj);
  private static string Text(CloudJson.Object o, string k) => o[k]?.AsString ?? throw new CloudFailure("unsupported_format");
  private static CloudJson S(ulong v) => CloudJson.From(v.ToString(CultureInfo.InvariantCulture));

  private static QueuedChange ChangeOf(CloudOutboxRow row, CloudOperation? operation = null)
  {
    try
    {
      // Part offsets belong to one source version, not to separate changes. A different content hash remains a
      // different version. Ordinary record revisions (no offset) each keep their own operation count.
      if (operation is { Source.Offset: not null } op)
        return new(op.Domain, op.Source.SourceId, op.Source.RecordId, op.Source.RawHash ?? op.Revision);
      if (operation is null && CloudJson.Parse(row.Bytes) is CloudJson.Object value && value["source"] is CloudJson.Object source
        && source["offset"]?.AsInteger is not null && source["sourceId"]?.AsString is { } sourceId
        && source["recordId"]?.AsString is { } recordId && (source["rawHash"]?.AsString ?? value["revision"]?.AsString) is { } version)
        return new(row.Domain, sourceId, recordId, version);
    }
    catch (CloudFailure)
    {
      // Counting must not turn an old unreadable operation into a store-load failure; the existing send path reports it.
    }
    return new("", "", row.OpId, "");
  }
  private void CountRow(CloudOutboxRow row, int direction)
  {
    if (row.State is not CloudOutboxState.Sent and not CloudOutboxState.Retired)
    {
      var bytes = bytesByDomain.GetValueOrDefault(row.Domain) + direction * (long)row.Bytes.Length;
      if (bytes == 0) bytesByDomain.Remove(row.Domain); else bytesByDomain[row.Domain] = bytes;
    }
    if (row.State is not (CloudOutboxState.Queued or CloudOutboxState.Sealed)) return;
    queuedCount += direction;
    var key = changesById[row.OpId];
    var count = queuedChanges.GetValueOrDefault(key) + direction;
    if (count == 0) queuedChanges.Remove(key); else queuedChanges[key] = count;
  }
  private void AddOutbox(CloudOutboxRow row, CloudOperation operation)
  {
    outboxAt.Add(row.OpId, outbox.Count);
    changesById.Add(row.OpId, ChangeOf(row, operation));
    outbox.Add(row); CountRow(row, 1); dirty = true;
  }
  private void ReplaceOutbox(int at, CloudOutboxRow row)
  {
    var before = outbox[at];
    if (before == row) return;
    CountRow(before, -1); outbox[at] = row; CountRow(row, 1); dirty = true;
  }
  private void RemoveOutbox(IReadOnlySet<string> ids)
  {
    if (!ids.Any(outboxAt.ContainsKey)) return;
    var kept = new List<CloudOutboxRow>(outbox.Count);
    foreach (var row in outbox)
    {
      if (ids.Contains(row.OpId))
      {
        CountRow(row, -1); outboxAt.Remove(row.OpId); changesById.Remove(row.OpId);
      }
      else { outboxAt[row.OpId] = kept.Count; kept.Add(row); }
    }
    outbox = kept; dirty = true;
  }

  private byte[] Encode() => CloudCanonical.Encode(CloudJson.Obj(("v", CloudJson.From(1)), ("subject", CloudJson.From(Subject)),
    ("metadata", CloudJson.Obj(metadata.Select(m => (m.Key, (CloudJson?)CloudJson.From(m.Value))).ToArray())),
    ("outbox", CloudJson.Arr(outbox.Select(r => (CloudJson)CloudJson.Obj(("opId", CloudJson.From(r.OpId)), ("domain", CloudJson.From(r.Domain)),
      ("bytes", CloudJson.From(Convert.ToBase64String(r.Bytes))), ("state", CloudJson.From(r.State.ToString())), ("reason", r.Reason is { } why ? CloudJson.From(why) : null),
      ("alone", r.Alone ? CloudJson.From(true) : null), ("parkedUntil", r.ParkedUntil > 0 ? CloudJson.From(r.ParkedUntil) : null),
      ("parkedAttempts", r.ParkedAttempts > 0 ? CloudJson.From(r.ParkedAttempts) : null))))),
    ("segments", CloudJson.Arr(segments.Select(s => (CloudJson)CloudJson.Obj(("descriptor", s.Descriptor.ToJson()), ("ciphertext", CloudJson.From(Convert.ToBase64String(s.Ciphertext))),
      ("opIds", CloudJson.Arr(s.OpIds.Select(i => CloudJson.From(i)))), ("receiptSeq", s.ReceiptSeq is { } q ? S(q) : null),
      ("retired", s.Retired ? CloudJson.From(true) : null), ("sentOnce", s.SentOnce ? CloudJson.From(true) : null))))),
    ("applied", CloudJson.Arr(applied.Order(StringComparer.Ordinal).Select(a => CloudJson.From(a)))),
    ("kindWaiting", CloudJson.Arr(kindWaiting.Select(k => (CloudJson)CloudJson.Obj(("seq", S(k.Seq)), ("deviceId", CloudJson.From(k.DeviceId)),
      ("domains", CloudJson.Arr(k.Domains.Select(d => CloudJson.From(d)))))))),
    ("otherClass", CloudJson.Arr(otherClass.Select(S))), ("spaceEvidence", SpaceEvidence())));

  /// One change, saved at once in one write. A failed write puts the last saved state back and rethrows.
  private T Change<T>(Func<T> change)
  {
    lock (gate)
    {
      try
      {
        var result = change();
        if (dirty) { slot.Write(Encode()); dirty = false; }
        return result;
      }
      catch { Load(); throw; }
    }
  }
  private void Change(Action change) => Change(() => { change(); return 0; });

  // ---- Metadata ----
  public string? Get(string key) { lock (gate) return metadata.TryGetValue(key, out var v) ? v : null; }
  public void Set(string key, string? value)
  {
    Change(() =>
    {
      if (metadata.TryGetValue(key, out var old) ? old == value : value is null) return;
      if (value is null) metadata.Remove(key); else metadata[key] = value;
      dirty = true;
    });
  }
  public long GetLong(string key) => long.TryParse(Get(key), NumberStyles.Integer, CultureInfo.InvariantCulture, out var v) ? v : 0;
  public void SetLong(string key, long? value) => Set(key, value?.ToString(CultureInfo.InvariantCulture));

  // ---- Outbox ----
  /// Queues this PC's own records, in order. A record already queued (same op id) is kept as first queued: a capture
  /// repeated after a crash makes the same ids, and the first copy (with its first stamp) is the one that travels.
  /// Own records count as applied here at once (this PC wrote them).
  public int Enqueue(IEnumerable<CloudOperation> operations)
  {
    var list = operations.ToArray();
    CloudPackFormat.Validate(list);
    return Change(() =>
    {
      var added = 0;
      foreach (var op in list)
      {
        if (outboxAt.ContainsKey(op.OpId)) continue;
        AddOutbox(new(op.OpId, op.Domain, CloudCanonical.Encode(op.ToJson()), CloudOutboxState.Queued), op);
        applied.Add(op.OpId);
        added++;
      }
      return added;
    });
  }
  public IReadOnlyList<CloudOutboxRow> Outbox { get { lock (gate) return outbox.ToArray(); } }
  public int QueuedCount { get { lock (gate) return queuedCount; } }
  /// The number shown as changes/files: all parts of one source version count once.
  public int LogicalQueuedCount { get { lock (gate) return queuedChanges.Count; } }
  /// Raw outbox operations for diagnostics (including parked rows); not the page's change count.
  public int OperationCount { get { lock (gate) return outbox.Count; } }
  /// Bytes of these kinds' records still in the queue (queued, sealed or parked), from memory: read once per capture.
  public long QueuedBytes(IReadOnlyCollection<string> domains)
  {
    lock (gate)
    {
      long total = 0;
      foreach (var (domain, bytes) in bytesByDomain) if (domains.Contains(domain)) total = checked(total + bytes);
      return total;
    }
  }
  /// Queued records ready to seal, in queue order (parked ones whose wait has passed come back first).
  public IReadOnlyList<CloudOutboxRow> Pending(long now) { lock (gate) return outbox.Where(r => r.State == CloudOutboxState.Queued || r.State == CloudOutboxState.Parked && r.ParkedUntil <= now && r.ParkedUntil > 0).ToArray(); }
  public void MarkAlone(IEnumerable<string> opIds)
  {
    var ids = opIds.ToHashSet(StringComparer.Ordinal);
    Change(() =>
    {
      foreach (var id in ids) if (outboxAt.TryGetValue(id, out var at) && !outbox[at].Alone) ReplaceOutbox(at, outbox[at] with { Alone = true });
    });
  }
  /// A record the service refused alone: kept, reported, retried later (one minute doubling to six hours).
  public void Park(string opId, string reason, long now) => Change(() =>
  {
    if (!outboxAt.TryGetValue(opId, out var at)) return;
    var row = outbox[at];
    ReplaceOutbox(at, row with
    {
      State = CloudOutboxState.Parked, Reason = reason, ParkedAttempts = row.ParkedAttempts + 1,
      ParkedUntil = now + Math.Min(21_600_000, 60_000L << Math.Min(row.ParkedAttempts, 20))
    });
  });
  public IReadOnlyList<CloudOutboxRow> Parked { get { lock (gate) return outbox.Where(r => r.State == CloudOutboxState.Parked).ToArray(); } }

  // ---- Sealed packs ----
  /// Saved before the first send, with its records marked sealed, in one write: a crash after this resends the very
  /// same signed bytes (same pack id, same request id), never a second pack of the same records.
  public void SaveSegment(CloudSealedSegment segment) => Change(() =>
  {
    var ids = segment.OpIds.ToHashSet(StringComparer.Ordinal);
    if (ids.Any(id => !outboxAt.TryGetValue(id, out var at) || outbox[at].State is not (CloudOutboxState.Queued or CloudOutboxState.Parked)))
      throw new CloudFailure("invalid_request");
    segments.Add(segment); dirty = true;
    foreach (var id in ids) { var at = outboxAt[id]; ReplaceOutbox(at, outbox[at] with { State = CloudOutboxState.Sealed }); }
  });
  public CloudSealedSegment? Unacknowledged() { lock (gate) return segments.FirstOrDefault(s => s.ReceiptSeq is null && !s.Retired); }
  /// The first pack waiting for its receipt that `allowed` takes (saved-password packs wait while their key is not here;
  /// memory's go on behind them).
  public CloudSealedSegment? Unacknowledged(Func<CloudSealedSegment, bool> allowed) { lock (gate) return segments.FirstOrDefault(s => s.ReceiptSeq is null && !s.Retired && allowed(s)); }
  /// Queued records that can never be sent any more (saved passwords sealed under a replaced key generation) leave the
  /// queue. Never a record that is sealed in a pack waiting for its receipt.
  public void DropQueued(Func<CloudOutboxRow, bool> drop) => Change(() =>
    RemoveOutbox(outbox.Where(r => r.State is (CloudOutboxState.Queued or CloudOutboxState.Parked) && drop(r)).Select(r => r.OpId).ToHashSet(StringComparer.Ordinal)));
  /// The outbox's identity: made once with this store, gone with it (a lost or rebuilt queue gets a new one, so no
  /// "already sent" mark of the old queue is ever trusted).
  public string OutboxId()
  {
    return Change(() =>
    {
      if (metadata.TryGetValue("outboxId", out var id)) return id;
      id = CloudBytes.NewTransportId(); metadata["outboxId"] = id; dirty = true; return id;
    });
  }
  public CloudSealedSegment? Segment(string segmentId) { lock (gate) return segments.FirstOrDefault(s => s.Descriptor.SegmentId == segmentId); }
  public void MarkSentOnce(string segmentId) => Change(() =>
  {
    for (var i = 0; i < segments.Count; i++)
      if (segments[i].Descriptor.SegmentId == segmentId && !segments[i].SentOnce) { segments[i] = segments[i] with { SentOnce = true }; dirty = true; }
  });
  /// The service's receipt for a pack: its records leave the queue and a memory pack's sealed bytes are let go (21 Nov:
  /// they were kept for the newest 64 packs and written again at every change; saved-password packs keep theirs). The newest 64 acknowledged packs keep only what
  /// the pull needs to recognise them: it does not download this PC's own packs again.
  public void Acknowledge(string segmentId, ulong seq) => Change(() =>
  {
    var at = segments.FindIndex(s => s.Descriptor.SegmentId == segmentId);
    if (at < 0) throw new CloudFailure("invalid_request");
    var segment = segments[at];
    var ids = segment.OpIds.ToHashSet(StringComparer.Ordinal);
    RecordPackReceipt(segment.Descriptor, seq, segment.OpIds);
    if (segment.ReceiptSeq != seq || segment.Descriptor.StorageClass == "brain" && segment.Ciphertext.Length > 0)
    {
      segments[at] = segment with { ReceiptSeq = seq, Ciphertext = segment.Descriptor.StorageClass == "brain" ? [] : segment.Ciphertext };
      dirty = true;
    }
    RemoveOutbox(ids);
    // Keep the newest 64 acknowledged packs for the pull's own-pack shortcut; older ones are forgotten.
    var acknowledged = segments.Where(s => s.ReceiptSeq is not null).ToList();
    if (acknowledged.Count > 64) { segments = segments.Except(acknowledged.Take(acknowledged.Count - 64)).ToList(); dirty = true; }
  });
  /// The service refused this pack for good: the pack is retired and its records go back to the queue.
  public void RetireSegment(string segmentId) => Change(() =>
  {
    var at = segments.FindIndex(s => s.Descriptor.SegmentId == segmentId);
    if (at < 0) throw new CloudFailure("invalid_request");
    var segment = segments[at];
    var ids = segment.OpIds.ToHashSet(StringComparer.Ordinal);
    if (!segment.Retired) { segments[at] = segment with { Retired = true }; dirty = true; }
    foreach (var id in ids)
      if (outboxAt.TryGetValue(id, out var index) && outbox[index].State == CloudOutboxState.Sealed)
        ReplaceOutbox(index, outbox[index] with { State = CloudOutboxState.Queued });
  });

  // ---- Applied ops (idempotent apply) ----
  public bool IsApplied(string opId) { lock (gate) return applied.Contains(opId); }
  public void MarkApplied(IEnumerable<string> opIds)
  {
    var ids = opIds.ToArray();
    if (ids.Length > 0) Change(() => { foreach (var id in ids) if (applied.Add(id)) dirty = true; });
  }

  // ---- Packs waiting for a kind this PC does not take yet ----
  public IReadOnlyList<CloudKindWaiting> KindWaiting { get { lock (gate) return kindWaiting.ToArray(); } }
  public void WaitForKind(CloudKindWaiting row) => Change(() =>
  {
    if (kindWaiting.Any(k => k.Seq == row.Seq)) return;
    kindWaiting.Add(row); kindWaiting.Sort((a, b) => a.Seq.CompareTo(b.Seq)); dirty = true;
  });
  public void KindTaken(ulong seq) => Change(() => { if (kindWaiting.RemoveAll(k => k.Seq == seq) > 0) dirty = true; });

  // ---- Feed positions of the other storage class (saved passwords: their own cursor, never memory's) ----
  public void NoteOtherClass(ulong seq) => Change(() => { if (otherClass.Add(seq)) dirty = true; });
  public bool IsOtherClass(ulong seq) { lock (gate) return otherClass.Contains(seq); }
}
