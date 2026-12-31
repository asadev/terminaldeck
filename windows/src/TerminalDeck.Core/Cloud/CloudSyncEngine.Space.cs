using System.Globalization;

namespace TerminalDeck.Core.Cloud;

public sealed partial class CloudSyncEngine
{
  private sealed class SpaceUpload(string digest, string revision, ulong[] names, ulong through)
  {
    public string Digest { get; } = digest;
    public string Revision { get; } = revision;
    public ulong[] Names { get; } = names;
    public ulong Through { get; } = through;
    public string List { get; } = Guid.NewGuid().ToString("D");
    public ulong NextFrom = 1;
  }
  private SpaceUpload? spaceUpload;
  private bool spaceFailureSaid;
  private Task<bool>? spaceHistory;
  private bool spaceHistoryPending;

  private void InitializeSpaceHistory()
  {
    if (!owners.OfType<CloudFolderOwner>().Any(owner => owner.Profile.Domain == CloudFileKind.ProjectFolders.Domain)
      || store.Get("space.historyTarget") is not null) return;
    // Pin the pre-upgrade position. New normal arrivals already write their evidence; only that older interval needs
    // a bounded verification replay. A restart resumes it rather than naming old packs from missing evidence.
    store.Set("space.historyTarget", Ledger.Cursor.ToString(CultureInfo.InvariantCulture));
    store.Set("space.historyCursor", "0");
  }

  private async Task<bool> PrepareHistoricalSpaceReceiptsAsync(CancellationToken ct)
  {
    var target = ulong.Parse(store.Get("space.historyTarget") ?? "0", CultureInfo.InvariantCulture);
    var cursor = ulong.Parse(store.Get("space.historyCursor") ?? "0", CultureInfo.InvariantCulture);
    if (cursor >= target) return true;
    var (currentEpoch, _) = await KeyAsync(null, ct);
    var page = await client.ChangesAsync(cursor, CloudFeedClient.FeedPageLimit, ct); var opened = 0;
    foreach (var entry in page.Segments.Where(entry => entry.Seq <= target))
    {
      ct.ThrowIfCancellationRequested();
      if (entry.Seq != cursor + 1) throw new CloudFailure("invalid_response");
      if (!store.HasPackReceipt(entry.Seq) && entry.Descriptor is { StorageClass: "brain", Purpose: "brain", Domains.Count: 1 } descriptor
        && descriptor.Domains[0] == CloudFileKind.ProjectFolders.Domain && descriptor.KeyEpoch == currentEpoch
        && Ledger.IsApplied(descriptor.SegmentId, entry.Seq, descriptor.Sha256)
        && Feed.Judge(entry.ToFeedEntry()) is CloudPackVerdict.Apply)
      {
        links[entry.Seq] = entry;
        var bytes = await PackBytesAsync(entry.ToFeedEntry(), descriptor, ct);
        if (bytes.LongLength != descriptor.Bytes || CloudBytes.Sha256Hex(bytes) != descriptor.Sha256) throw new CloudFailure("checksum_mismatch");
        var envelope = CloudContentEnvelope.Parse(bytes);
        if (envelope.BlobId != descriptor.SegmentId || envelope.Epoch != descriptor.KeyEpoch || envelope.StorageClass != "brain" || envelope.Purpose != "brain")
          throw new CloudFailure("checksum_mismatch");
        var (_, key) = await KeyAsync(descriptor.KeyEpoch, ct);
        var operations = CloudPackFormat.Decode(CloudBrainContent.Open(envelope, subject, key));
        if (operations.Count != descriptor.OpCount || operations.Any(operation => operation.Domain != CloudFileKind.ProjectFolders.Domain)) throw new CloudFailure("checksum_mismatch");
        // This is proof of an old completed apply, never a second apply or a guessed receipt from a current head.
        if (operations.All(operation => store.IsApplied(operation.OpId)))
          store.NoteReceivedPack(descriptor, entry.Seq, operations.Select(operation => operation.OpId).ToArray());
        opened++;
      }
      cursor = entry.Seq;
      if (opened >= 4) break;
    }
    if (cursor == ulong.Parse(store.Get("space.historyCursor") ?? "0", CultureInfo.InvariantCulture) && cursor < target) throw new CloudFailure("invalid_response");
    store.Set("space.historyCursor", cursor.ToString(CultureInfo.InvariantCulture));
    return cursor >= target;
  }

  private bool SpaceWaits() => State().Phase != CloudSyncPhase.Level || !Feed.ReachedEnd || Feed.CatchUpPending
    || Ledger.Held.Count > 0 || Ledger.Deferred.Count > 0 || Ledger.Refused.Any(row => row.Reason != FirstUploadPassedOver && !store.IsOtherClass(row.Seq))
    || SecretsFeed?.Ledger.Held.Count > 0 || SecretsFeed?.Ledger.Deferred.Count > 0 || WaitingSecretSequences.Count > 0
    || secretOwners.OfType<CloudSecretsLogicalAdapter>().Any(owner => owner.SaveRetryDelay is not null);

  /// Existing rounds publish at most two service pages, behind all owner work. No timer, capability question or off
  /// claim. A changed source invalidates the snapshot; an unfinished/rejected page is never called a finished list.
  private async Task PublishSpaceNamesAsync(CancellationToken ct)
  {
    var owner = owners.OfType<CloudFolderOwner>().SingleOrDefault(owner => owner.Profile.Domain == CloudFileKind.ProjectFolders.Domain);
    if (owner is null) return;
    var clock = now();
    var previouslyNamed = store.Get("space.digest") is not null || spaceUpload is not null;
    try
    {
      if (SpaceWaits())
      {
        spaceUpload = null; spaceHistoryPending = false;
        if (previouslyNamed && store.Get("space.waiting") != "1")
        { await client.NameSpaceAsync(null, 1, ct); store.Set("space.waiting", "1"); }
        return;
      }
      if (store.GetLong("space.retryAt") is var retry && retry > clock && retry - clock <= 86_400_000) return;
      if (spaceHistory is not null || store.Get("space.historyTarget") != store.Get("space.historyCursor"))
      {
        if (spaceHistory is null)
        {
          spaceHistory = Task.Run(() => PrepareHistoricalSpaceReceiptsAsync(lifetime.Token), CancellationToken.None);
          _ = TrackWorkAsync(spaceHistory);
        }
        var history = spaceHistory;
        try
        {
          await WaitForOwnerAsync(history, ct);
          var complete = await history;
          spaceHistory = null; spaceHistoryPending = !complete;
          if (!complete) return;
        }
        catch (TimeoutException) { spaceHistoryPending = true; _ = NotifyReadyAsync(history); return; }
      }
      if (spaceUpload is not null && spaceUpload.Revision != owner.SpaceRevision) spaceUpload = null;
      if (spaceUpload is null)
      {
        var through = Ledger.Cursor;
        var files = new List<CloudSpaceFile>(); string? after = null, revision = null;
        do
        {
          var page = await owner.ReplacedProjectFilesAsync(after, 128, ct);
          if (revision is not null && revision != page.Revision) return;
          revision = page.Revision; files.AddRange(page.Files); after = page.Next;
          ct.ThrowIfCancellationRequested();
        } while (after is not null);
        if (files.Count == 0 && !previouslyNamed) return;
        var aside = Ledger.Deferred.Select(row => row.Seq).Concat(store.KindWaiting.Select(row => row.Seq)).Concat(WaitingSecretSequences).ToHashSet();
        var (epoch, _) = await KeyAsync(null, ct);
        var names = store.ProjectSpaceNames(files, through, aside, epoch);
        if (names.Count == 0)
        {
          // No proof to renew an earlier list: withdraw it. An empty capability claim is never sent instead.
          if (previouslyNamed && store.Get("space.waiting") != "1")
          { await client.NameSpaceAsync(null, 1, ct); store.Set("space.waiting", "1"); }
          return;
        }
        var digest = CloudBytes.Sha256Hex(System.Text.Encoding.UTF8.GetBytes(through.ToString(CultureInfo.InvariantCulture) + "\n" + string.Join(",", names)));
        if (store.Get("space.waiting") != "1" && store.Get("space.digest") == digest && store.GetLong("space.nextAt") is var next && next > clock && next - clock <= 86_400_000) return;
        spaceUpload = new(digest, revision ?? owner.SpaceRevision, names.ToArray(), through);
      }
      for (var sent = 0; sent < 2 && spaceUpload is { } upload; sent++)
      {
        if (SpaceWaits() || upload.Revision != owner.SpaceRevision)
        { spaceUpload = null; await client.NameSpaceAsync(null, 1, ct); store.Set("space.waiting", "1"); return; }
        var page = CloudSpaceNames.At(upload.Names, upload.Through, upload.List, upload.NextFrom);
        var answer = await client.NameSpaceAsync(page, 0, ct);
        var expected = upload.Through - upload.NextFrom >= CloudSpaceNames.Page ? upload.NextFrom + CloudSpaceNames.Page : (ulong?)null;
        if (answer.Next != expected || answer.Refused != 0) throw new CloudFailure("baseline_changed", retryable: true);
        if (expected is { } from) upload.NextFrom = from;
        else
        {
          store.Set("space.digest", upload.Digest); store.Set("space.waiting", null); store.SetLong("space.nextAt", clock + 86_400_000);
          spaceUpload = null; spaceFailureSaid = false;
        }
      }
    }
    catch (Exception error) when (error is not OperationCanceledException and not OutOfMemoryException)
    {
      spaceUpload = null; spaceHistory = null; spaceHistoryPending = false;
      store.SetLong("space.retryAt", clock + (error is CloudFailure { Retryable: false } ? 86_400_000 : 3_600_000));
      if (!spaceFailureSaid) { log("cloud space: replaced-version list could not be confirmed; retrying"); spaceFailureSaid = true; }
    }
  }
}
