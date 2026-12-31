namespace TerminalDeck.Core.Cloud;

public sealed partial class CloudFolderOwner
{
  // Large content uses files throughout capture, upload, assembly, replacement and the existing versions/Bin APIs.
  // This index belongs to the owner, so no byte-array-only shared keeper or other kind's index is rewritten here.
  private sealed class StreamKept
  {
    public string Path { get; set; } = ""; public string Hash { get; set; } = ""; public long Bytes { get; set; }
    public long At { get; set; } public string Device { get; set; } = ""; public long Until { get; set; } public bool Binned { get; set; }
    [System.Text.Json.Serialization.JsonIgnore] public CloudFolderKept Value => new(Path, Name(Path), Place(Path), At, Device, Bytes, Until, Hash);
  }
  private string StreamContentPath(string hash) => Path.Combine(StateRoot, "stream-kept", hash);
  private void AlignLocalSpelling(string path, CloudFolderEngine engine, CloudFolderLocalPaths.Permission permission)
  {
    // Only the one local file can change the PRIVATE copy's spelling; genuine local twins never coalesce.
    if (Base(path) is not null || filesAt.Locate(path) is not { } place || !CloudFolderDisk.UniqueSpelling(place.Root, place.Relative)) return;
    var oldPaths = state.Base.Keys.Where(p => p != path && string.Equals(p, path, StringComparison.OrdinalIgnoreCase)).ToArray();
    if (oldPaths.Length != 1 || !CloudFolderDisk.AlignSpelling(CopyRoot, path, () => permission.IsCurrent)) return;
    var oldPath = oldPaths[0];
    state.Base[path] = state.Base[oldPath]; state.Base.Remove(oldPath);
    if (state.Presence.Remove(oldPath, out var present)) state.Presence[path] = present;
    state.Seen.Remove(oldPath); state.Gone.Remove(oldPath);
    engine.RenameLocalPath(oldPath, path);
  }
  private bool StreamPath(string path) => filesAt.StampOf(path)?.Bytes > CloudFolderDisk.InMemoryBytes || CloudFolderDisk.StampOf(CopyRoot, path)?.Bytes > CloudFolderDisk.InMemoryBytes
    || state.StreamVersions.Any(v => v.Path == path && v.Binned);
  private string? CopyFingerprint(string path) => CloudFolderDisk.StampOf(CopyRoot, path)?.Bytes > CloudFolderDisk.InMemoryBytes
    ? CloudFolderDisk.Inspect(CopyRoot, path)?.Hash : CloudFolderDisk.Read(CopyRoot, path) is { IsFile: true } copy ? Hash(copy.Bytes!) : null;
  private CloudFolderDisk.Content? InspectLocal(string path)
  {
    if (Permission(path) is not { } permission || filesAt.Locate(path) is not { } place) return null;
    var content = CloudFolderDisk.Inspect(place.Root, place.Relative);
    return permission.IsCurrent ? content : null;
  }
  private CloudFolderDisk.Kind LocalKind(string path) => Permission(path) is not null && filesAt.Locate(path) is { } place
    ? CloudFolderDisk.KindOf(place.Root, place.Relative) : CloudFolderDisk.Kind.Blocked;
  private void WriteLocalFile(string path, CloudFolderDisk.Content source, string? expecting)
  {
    if (!Permitted(path) || filesAt.Locate(path) is not { } place) throw new CloudFailure("version_changed");
    CloudFolderDisk.WriteFile(place.Root, place.Relative, source, expecting, () => FinalPermission(path));
  }
  private void WriteCopyFile(string path, CloudFolderDisk.Content source, string? expecting)
  {
    CloudFolderDisk.WriteFile(CopyRoot, path, source, expecting, () => FinalPermission(path));
    copyTouched.Add(path);
  }
  private void RemoveLocalFile(string path, string expecting)
  {
    if (!Permitted(path) || filesAt.Locate(path) is not { } place) throw new CloudFailure("version_changed");
    CloudFolderDisk.RemoveFile(place.Root, place.Relative, expecting, () => FinalPermission(path));
  }
  private CloudFolderDisk.Content? KeptStreamFile(string hash) => CloudBin.IsSha(hash) && CloudFolderDisk.InspectFile(StreamContentPath(hash)) is { } content && content.Hash == hash ? content : null;
  private long KeepStream(string path, CloudFolderDisk.Content source, long at, string device, bool binned = false)
  {
    var target = StreamContentPath(source.Hash);
    if (KeptStreamFile(source.Hash) is null)
    {
      Directory.CreateDirectory(Path.GetDirectoryName(target)!);
      CloudFolderDisk.WriteFile(Path.GetDirectoryName(target)!, Path.GetFileName(target), source, null);
    }
    if (binned) foreach (var earlier in state.StreamVersions.Where(v => v.Path == path && v.Hash != source.Hash)) earlier.Binned = false;
    var kept = state.StreamVersions.FirstOrDefault(v => v.Path == path && v.Hash == source.Hash);
    if (kept is null) state.StreamVersions.Add(kept = new StreamKept { Path = path, Hash = source.Hash, Bytes = source.Bytes, At = at, Device = device });
    kept.Until = Math.Max(kept.Until, now() + CloudBin.KeptFor); kept.Binned |= binned;
    Save(); // The losing bytes and their openable index are durable before a working file can change.
    return kept.Until;
  }
  private void TakeStreamBin(string path, long at)
  {
    foreach (var kept in state.StreamVersions.Where(v => v.Path == path && v.Binned)) { kept.Binned = false; kept.Until = Math.Max(kept.Until, at + CloudBin.KeptFor); }
  }
  private bool AdoptStreamToLocal(string path, CloudFolderDisk.Content copy, CloudFolderDisk.Content? local, CloudFolderEngine engine, bool rejoin)
  {
    if (local?.Hash != copy.Hash)
    {
      if (local is not null)
      {
        if (!EnsureSafetyCopy()) return false;
        var until = KeepStream(path, local, local.Modified, DeviceId);
        state.Lines[path] = new LineRow { Device = engine.CurrentVersion(path)?.OriginDevice ?? DeviceId, KeptUntil = until, At = now() };
      }
      WriteLocalFile(path, copy, local?.Hash);
    }
    var at = engine.CurrentVersion(path)?.CreatedAt ?? copy.Modified;
    SetLocalModified(path, at);
    SetBase(path, copy.Hash, copy.Bytes, filesAt.Modified(path) ?? at);
    if (rejoin) DeleteState().ClearMark(path);
    TakeFromBin(ItemKey(path), now());
    return true;
  }
  private bool RecordStreamLocal(string path, CloudFolderDisk.Content local, CloudFolderDisk.Content? copy)
  {
    if (!MayRecord(local.Bytes)) return false;
    var known = Base(path);
    var copiedAt = known?.Bytes == local.Bytes && known.Modified == local.Modified ? Math.Max(local.Modified, copy?.Modified ?? local.Modified) + 2 : local.Modified;
    WriteCopyFile(path, local, copy?.Hash);
    Spent(local.Bytes);
    CloudFolderDisk.SetModified(CopyRoot, path, copiedAt);
    SetBase(path, local.Hash, local.Bytes, local.Modified);
    state.Gone.Remove(path);
    return true;
  }
  private bool SettleStream(string path, CloudFolderEngine engine, CloudFolderLocalPaths.Permission permission)
  {
    var local = InspectLocal(path);
    if (local is null || local.Bytes > Profile.MaximumFileBytes) return false;
    AfterReadForTests?.Invoke(path);
    if (!permission.IsCurrent) return false;
    var copyKind = CloudFolderDisk.KindOf(CopyRoot, path);
    var copy = CloudFolderDisk.Inspect(CopyRoot, path);
    if (copyKind == CloudFolderDisk.Kind.Blocked || copyKind == CloudFolderDisk.Kind.File && copy is null) return false;
    if (CloudChoiceStands(path, local.Hash, engine)) return false;
    var mark = DeleteState().Mark(path)?.Mark;
    if (mark == CloudLocalMark.OnlyOnThisPc) return false;
    if (mark == CloudLocalMark.NotOnThisPc)
    {
      if (engine.KnownVersion(path, local.Hash))
      {
        if (copy is not null && AdoptStreamToLocal(path, copy, local, engine, true)) DeleteState().ClearMark(path);
        return false;
      }
      if (copy is not null) KeepStream(path, copy, engine.CurrentVersion(path)?.CreatedAt ?? copy.Modified, engine.CurrentVersion(path)?.OriginDevice ?? DeviceId);
      if (!RecordStreamLocal(path, local, copy)) return false;
      DeleteState().ClearMark(path);
      return true;
    }
    var known = Base(path);
    if (local.Hash == copy?.Hash || known is not null && local.Hash == known.Hash && copy?.Hash == known.Hash)
    { SetBase(path, local.Hash, local.Bytes, local.Modified); return false; }
    if (copy is null || copy.Hash == known?.Hash) return RecordStreamLocal(path, local, copy);
    if (engine.CurrentVersion(path) is not { } arrived || arrived.RawHash != copy.Hash) return false;
    var successor = known?.Hash == local.Hash && engine.DescendsFromBytes(path, arrived.Parents, local.Hash);
    var localAt = CloudBootFilesFormat.Clamp(local.Modified, engine.LatestTime(path, arrived.Parents), now());
    var arrivedWins = successor || CloudBootFilesFormat.NewestInstructionFile(new(localAt, DeviceId), new(arrived.CreatedAt, arrived.OriginDevice), now()) == CloudBootFilesNewest.Arrived;
    if (arrivedWins) { AdoptStreamToLocal(path, copy, local, engine, false); return false; }
    KeepStream(path, copy, arrived.CreatedAt, arrived.OriginDevice);
    engine.SetNextParents(path, arrived.Parents);
    return RecordStreamLocal(path, local, copy);
  }
  private bool ArriveStream(string path, CloudFolderEngine engine, bool rejoin)
  {
    if (filesAt.CaseClash(path) || filesAt.FileFolderClash(path) || CloudFolderDisk.Inspect(CopyRoot, path) is not { } copy) return false;
    var kind = LocalKind(path);
    if (kind == CloudFolderDisk.Kind.Blocked) return false;
    var local = kind == CloudFolderDisk.Kind.File ? InspectLocal(path) : null;
    if (kind == CloudFolderDisk.Kind.File && local is null) return false;
    if (local is null) return (Base(path) is null || rejoin) && AdoptStreamToLocal(path, copy, null, engine, rejoin);
    if (rejoin || local.Hash == copy.Hash) return AdoptStreamToLocal(path, copy, local, engine, rejoin);
    if (Permission(path) is not { } permission) return false;
    if (SettleStream(path, engine, permission)) CompareCopy(engine, [path]);
    return CloudFolderDisk.Inspect(CopyRoot, path)?.Hash == Base(path)?.Hash;
  }
  private void KeptBesideStream(CloudFolderEngine.Part item, CloudFolderEngine engine)
  {
    var path = item.Relative;
    if (engine.CurrentVersion(path) is not { } current || current.Version == item.Version || current.RawHash == item.ResourceHash
      || CloudFolderDisk.Inspect(CopyRoot, path) is not { } copy || copy.Hash != current.RawHash || engine.RetainedFile(item.ResourceHash) is not { } arrived) return;
    var ancestor = engine.Follows(path, current.Parents, item.Version);
    var successor = engine.Follows(path, item.Parents, current.Version);
    var useArrived = !ancestor && (successor || CloudBootFilesFormat.NewestInstructionFile(new(current.CreatedAt, current.OriginDevice), new(item.Op.CreatedAt, item.Op.OriginDevice), now()) == CloudBootFilesNewest.Arrived);
    if (!useArrived) { KeepStream(path, arrived, item.Op.CreatedAt, item.Op.OriginDevice); return; }
    KeepStream(path, copy, current.CreatedAt, current.OriginDevice);
    WriteCopyFile(path, arrived, copy.Hash);
    CloudFolderDisk.SetModified(CopyRoot, path, item.Op.CreatedAt);
    engine.AdoptArrival(path, item.Version, item.Parents, item.Op.CreatedAt, item.ResourceHash, item.Bytes, item.Op.OriginDevice);
  }
  private bool KeptBesideStreamByCapitals(CloudFolderEngine.Part item, CloudFolderEngine engine)
  {
    if (engine.RetainedFile(item.ResourceHash) is not { } source || !FolderPresent() || Permission(item.Relative) is not { } original) return false;
    var slash = item.Relative.LastIndexOf('/');
    var parent = slash < 0 ? "" : item.Relative[..slash];
    for (var number = 1; number <= 99; number++)
    {
      var name = CloudFolderFormat.BesideName(Name(item.Relative), deviceName(item.Op.OriginDevice) ?? "another device", number);
      var beside = parent.Length == 0 ? name : parent + "/" + name;
      if (Permission(beside) is null || filesAt.CaseClash(beside)) continue;
      var kind = LocalKind(beside);
      if (kind == CloudFolderDisk.Kind.Blocked) continue;
      if (kind == CloudFolderDisk.Kind.File) { if (InspectLocal(beside)?.Hash == source.Hash) return true; continue; }
      if (!original.IsCurrent) return false;
      WriteLocalFile(beside, source, null);
      return InspectLocal(beside)?.Hash == source.Hash;
    }
    return false;
  }

  private string? OpenStream(string path, string hash)
  {
    if (KeptStreamFile(hash) is not { } content) return null;
    var folder = Path.Combine(StateRoot, "opened", hash[..12]);
    try
    {
      Directory.CreateDirectory(folder);
      if (CloudFolderDisk.Inspect(folder, Name(path))?.Hash != hash) CloudFolderDisk.WriteFile(folder, Name(path), content, null);
      return Path.Combine(folder, Name(path));
    }
    catch (CloudFailure) { return null; }
  }
  private void SweepStreams(long before)
  {
    var expired = state.StreamVersions.Where(v => v.Until <= before).ToArray();
    foreach (var row in expired) state.StreamVersions.Remove(row);
    foreach (var hash in expired.Select(v => v.Hash).Distinct().Where(h => state.StreamVersions.All(v => v.Hash != h)))
    {
      try { File.Delete(StreamContentPath(hash)); }
      catch (Exception e) when (e is IOException or UnauthorizedAccessException) { Report(e); }
    }
  }
  private void DropStreamBin(string path)
  {
    var removed = state.StreamVersions.Where(v => v.Path == path && v.Binned).ToArray();
    foreach (var row in removed) state.StreamVersions.Remove(row);
    foreach (var hash in removed.Select(v => v.Hash).Distinct().Where(h => state.StreamVersions.All(v => v.Hash != h)))
    {
      try { File.Delete(StreamContentPath(hash)); }
      catch (Exception e) when (e is IOException or UnauthorizedAccessException) { Report(e); }
    }
  }
  private bool PutBackStream(string path)
  {
    var row = state.StreamVersions.FirstOrDefault(v => v.Path == path && v.Binned);
    if (row is null || KeptStreamFile(row.Hash) is not { } content || LocalKind(path) == CloudFolderDisk.Kind.Blocked) return false;
    var local = LocalKind(path) == CloudFolderDisk.Kind.File ? InspectLocal(path) : null;
    if (LocalKind(path) == CloudFolderDisk.Kind.File && local is null) return false;
    if (local?.Hash != row.Hash)
    {
      if (local is not null) KeepStream(path, local, local.Modified, DeviceId);
      WriteLocalFile(path, content, local?.Hash);
    }
    DeleteState().ClearMark(path); TakeFromBin(ItemKey(path), now()); dirty = true;
    return true;
  }
  private void BringBackStream(string path, CloudBringBackDestination to, CloudFolderEngine engine)
  {
    var localKind = LocalKind(path);
    if (localKind == CloudFolderDisk.Kind.Blocked) throw new CloudFailure("unavailable");
    var local = localKind == CloudFolderDisk.Kind.File ? InspectLocal(path) : null;
    if (localKind == CloudFolderDisk.Kind.File && local is null) throw new CloudFailure("version_changed");
    var copy = CloudFolderDisk.Inspect(CopyRoot, path);
    if (to == CloudBringBackDestination.Cloud)
    {
      if (local is null) throw new CloudFailure("unavailable");
      if (copy is not null && copy.Hash != local.Hash) KeepStream(path, copy, copy.Modified, engine.CurrentVersion(path)?.OriginDevice ?? DeviceId);
      WriteCopyFile(path, local, copy?.Hash);
      CloudFolderDisk.SetModified(CopyRoot, path, local.Modified);
      SetBase(path, local.Hash, local.Bytes, local.Modified);
      var before = engine.CurrentVersion(path)?.Version;
      CompareCopy(engine, [path]);
      if (engine.CurrentVersion(path)?.Version == before) engine.Resend(path);
      DeleteState().ClearMark(path);
    }
    else
    {
      if (copy is null || !AdoptStreamToLocal(path, copy, local, engine, true)) throw new CloudFailure("unavailable");
    }
    TakeFromBin(ItemKey(path), now());
  }

  private void JournalStreamRemoval(string path, CloudDeleteIntent intent, CloudFolderEngine engine)
  {
    var modern = deleteRuleOpen();
    if (intent.Scope == CloudDeleteScope.Cloud && !modern) throw new CloudFailure("invalid_request");
    var kind = LocalKind(path);
    if (kind == CloudFolderDisk.Kind.Blocked) throw new CloudFailure("unsafe_configuration");
    var local = kind == CloudFolderDisk.Kind.File ? InspectLocal(path) : null;
    if (kind == CloudFolderDisk.Kind.File && local is null) throw new CloudFailure("version_changed");
    var copy = CloudFolderDisk.Inspect(CopyRoot, path);
    if (intent.Scope == CloudDeleteScope.Everywhere && local is not null && copy?.Hash != local.Hash)
    {
      if (copy is not null) KeepStream(path, copy, copy.Modified, engine.CurrentVersion(path)?.OriginDevice ?? DeviceId);
      WriteCopyFile(path, local, copy?.Hash);
      CloudFolderDisk.SetModified(CopyRoot, path, local.Modified);
      CompareCopy(engine, [path]); copy = CloudFolderDisk.Inspect(CopyRoot, path);
    }
    if (engine.CurrentVersion(path) is not { } current)
    {
      if (!Book.Binned.ContainsKey(path)) throw new CloudFailure("unavailable");
      FinishJournaled(path, intent, engine); return;
    }
    copy ??= Book.Binned.TryGetValue(path, out var saved) ? KeptStreamFile(saved) : null;
    if (copy is null || copy.Hash != current.RawHash || !EnsureSafetyCopy()) throw new CloudFailure("unavailable");
    if (CloudFolderDisk.KindOf(CopyRoot, path) == CloudFolderDisk.Kind.Absent) WriteCopyFile(path, copy, null);
    KeepStream(path, copy, intent.At, intent.Mac, true);
    Book.Bin[path] = CloudFileDeleteBook.Store(GroupOf(intent, path)); Book.Binned[path] = copy.Hash;
    Save(); CrashPointForTests?.Invoke("press:afterBin");
    if (intent.Scope == CloudDeleteScope.Everywhere && local is not null) RemoveLocalFile(path, local.Hash);
    if (modern)
    {
      Book.Sending[path] = new CloudFileDeleteBook.SendingRow { Scope = CloudDeleteText.Raw(intent.Scope), By = CloudDeleteText.Raw(intent.By), Mac = intent.Mac,
        Session = intent.Session, Agent = intent.Agent, At = intent.At, Group = intent.Group, AfterSeq = engine.LastSeq };
      Save();
    }
    CloudFolderDisk.RemoveFile(CopyRoot, path, current.RawHash, () => Permitted(path));
    CrashPointForTests?.Invoke("press:afterCopy");
    CompareCopy(engine, [path]);
    FinishJournaled(path, intent, engine);
  }
  private void ApplyStreamHead(CloudFileDeleteRecords.Head head, CloudFolderEngine engine, CloudFolderEngine.VersionInfo current, CloudDeleteTravelRemoval travel)
  {
    var path = head.Place;
    var kind = LocalKind(path);
    if (kind == CloudFolderDisk.Kind.Blocked) return;
    var local = kind == CloudFolderDisk.Kind.File ? InspectLocal(path) : null;
    if (kind == CloudFolderDisk.Kind.File && local is null) return;
    var cloudOnly = travel.Intent?.Scope == CloudDeleteScope.Cloud;
    if (!cloudOnly && local is not null && local.Hash != current.RawHash) return;
    var content = cloudOnly ? CloudFolderDisk.Inspect(CopyRoot, path) : local ?? engine.RetainedFile(current.RawHash);
    if (content is null || !EnsureSafetyCopy()) return;
    var group = travel.Intent is { } intent ? GroupOf(intent, path)
      : CloudFileDeleteRecords.LegacyGroup(DeleteItem(path), head.Mac, deviceName(head.Mac) ?? CloudDeleteWords.AnotherDevice, head.At, CloudBinEra.OlderVersion);
    KeepStream(path, content, head.At, head.Mac, true); Book.Bin[path] = CloudFileDeleteBook.Store(group);
    if (!cloudOnly && local is not null) RemoveLocalFile(path, current.RawHash);
    if (cloudOnly && local is not null) DeleteState().PutMark(new(path, CloudLocalMark.OnlyOnThisPc, head.At)); else DeleteState().ClearMark(path);
    Book.Applying.Add(path); Save(); CrashPointForTests?.Invoke("arrival:beforeCopy");
    if (CloudFolderDisk.KindOf(CopyRoot, path) == CloudFolderDisk.Kind.File) CloudFolderDisk.RemoveFile(CopyRoot, path, current.RawHash, () => Permitted(path));
    CrashPointForTests?.Invoke("arrival:afterCopy");
    FinishHead(head, engine);
  }

  private bool WithdrawStreamRemoval(string path, CloudFileDeleteBook.WithdrawnRow row, CloudFolderEngine engine)
  {
    var binned = state.StreamVersions.FirstOrDefault(v => v.Path == path && v.Binned);
    if (binned is null) return false;
    if (engine.CurrentVersion(path) is null)
    {
      var kind = LocalKind(path);
      if (kind == CloudFolderDisk.Kind.Blocked) return true; // Still pending; a later pass retries this path.
      var content = kind == CloudFolderDisk.Kind.File ? InspectLocal(path) : KeptStreamFile(binned.Hash);
      if (content is null) return true;
      var copyKind = CloudFolderDisk.KindOf(CopyRoot, path);
      var copy = CloudFolderDisk.Inspect(CopyRoot, path);
      if (copyKind == CloudFolderDisk.Kind.Blocked || copyKind == CloudFolderDisk.Kind.File && copy is null) return true;
      if (copy is not null && copy.Hash != content.Hash) KeepStream(path, copy, copy.Modified, DeviceId);
      if (copy?.Hash != content.Hash) WriteCopyFile(path, content, copy?.Hash);
      CloudFolderDisk.SetModified(CopyRoot, path, content.Modified);
      engine.SetNextParents(path, row.Parents);
      engine.ReconcileAll([path]);
      SetBase(path, content.Hash, content.Bytes, filesAt.Modified(path) ?? content.Modified);
      if (kind == CloudFolderDisk.Kind.File) DeleteState().ClearMark(path);
      else DeleteState().PutMark(new(path, CloudLocalMark.NotOnThisPc, now()));
    }
    TakeFromBin(ItemKey(path), now()); Book.Bin.Remove(path);
    DeleteState().ClearIntent(path); Book.Binned.Remove(path);
    Book.SetRowError(path, CloudDeleteWords.CloudNeedsUpdatedDevices, now());
    row.Done = true; dirty = true;
    return true;
  }
}
