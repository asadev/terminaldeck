namespace TerminalDeck.Core.Cloud;

public sealed partial class CloudFolderEngine
{
  public CloudFolderDisk.Content? RetainedFile(string hash) => IsHash(hash) && CloudFolderDisk.InspectFile(Retained(hash)) is { } file && file.Hash == hash ? file : null;
  private void RetainFile(CloudFolderDisk.Content file)
  {
    var target = Retained(file.Hash);
    if (File.Exists(target))
    {
      if (RetainedFile(file.Hash) is null) throw new CloudFailure("checksum_mismatch");
      return;
    }
    Directory.CreateDirectory(Path.GetDirectoryName(target)!);
    CloudFolderDisk.WriteFile(Path.GetDirectoryName(target)!, Path.GetFileName(target), file, null);
  }
  private bool CaptureStream(string path, CloudFolderDisk.Stamp stamp, long mtime, FileRow? previous)
  {
    if (CloudFolderDisk.Inspect(copy, path) is not { } file || file.Bytes != stamp.Bytes || CloudFolderDisk.StampOf(copy, path) != stamp) return false;
    if (previous is { Pending: true })
    {
      if (file.Hash == previous.Hash) { previous.Pending = false; previous.Bytes = stamp.Bytes; previous.Mtime = mtime; }
      return false;
    }
    if (previous is { Archived: false } && previous.Hash == file.Hash) { previous.Bytes = stamp.Bytes; previous.Mtime = mtime; return false; }
    RetainFile(file);
    var version = Guid.NewGuid().ToString("D");
    var at = CloudBootFilesFormat.Clamp(file.Modified, previous?.CreatedAt, now());
    var parents = nextParents.Remove(path, out var beside) ? beside : previous is null ? [] : [previous.Version];
    var store = previous?.StoreId ?? state.StoreId;
    var key = previous?.Key ?? "file/" + sourceId + "/" + path;
    Journal("put", path, store, key, version, parents, at, file.Hash, file.Bytes);
    state.Files[path] = new FileRow { Hash = file.Hash, Bytes = file.Bytes, Mtime = mtime, StoreId = store, Key = key, Version = version,
      Parents = parents, CreatedAt = at, RawHash = file.Hash, RawBytes = file.Bytes, OriginDevice = deviceId };
    return true;
  }

  private void AssembleStream(Part part, KeyValuePair<string, PartRow>[] rows)
  {
    if (RetainedFile(part.ResourceHash) is not null) return;
    var folder = Path.Combine(root, "retained");
    Directory.CreateDirectory(folder);
    var temporary = Path.Combine(folder, ".td-cloud-assemble-" + Guid.NewGuid().ToString("N"));
    try
    {
      using (var output = new FileStream(temporary, FileMode.CreateNew, FileAccess.Write, FileShare.None, 1_048_576))
      {
        foreach (var (id, _) in rows.OrderBy(r => r.Value.Index))
        {
          using var input = new FileStream(PartFile(id), FileMode.Open, FileAccess.Read, FileShare.Read);
          input.CopyTo(output);
        }
        output.Flush(true);
      }
      if (CloudFolderDisk.InspectFile(temporary) is not { } file || file.Bytes != part.Bytes || file.Hash != part.ResourceHash) throw new CloudFailure("checksum_mismatch");
      File.Move(temporary, Retained(part.ResourceHash), false);
    }
    catch (Exception e) when (e is IOException or UnauthorizedAccessException) { throw new CloudFailure("checksum_mismatch"); }
    finally
    {
      try { if (File.Exists(temporary)) File.Delete(temporary); }
      catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
    }
  }

  private string PlaceStream(Part part, Func<string, long, Placement> projection)
  {
    var file = RetainedFile(part.ResourceHash) ?? throw new CloudFailure("checksum_mismatch");
    var permission = projection(part.Relative, file.Bytes);
    string Done(string status, string? reason)
    {
      Record(part, status, reason);
      if (status != "waiting")
        foreach (var (id, body) in state.Parts.Where(p => p.Value.Identity == part.Identity && p.Value.Body))
        {
          body.Body = false;
          try { File.Delete(PartFile(id)); }
          catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
        }
      return status;
    }
    if (!permission.Write) return Done("archived", permission.Reason);
    var previous = state.Files.GetValueOrDefault(part.Relative);
    void Remember()
    {
      state.Files[part.Relative] = new FileRow { Hash = file.Hash, Bytes = file.Bytes, Mtime = MtimeOf(part.Relative), StoreId = part.StoreId, Key = part.Key,
        Version = part.Version, Parents = part.Parents.ToList(), CreatedAt = part.Op.CreatedAt, RawHash = file.Hash, RawBytes = file.Bytes,
        OriginDevice = part.Op.OriginDevice.ToLowerInvariant(), Imported = true };
    }
    try
    {
      var kind = CloudFolderDisk.KindOf(copy, part.Relative);
      if (kind == CloudFolderDisk.Kind.Blocked) return Done("waiting", "unsafe_configuration");
      var local = kind == CloudFolderDisk.Kind.File ? CloudFolderDisk.Inspect(copy, part.Relative) : null;
      if (kind == CloudFolderDisk.Kind.File && local is null) return Done("waiting", "version_changed");
      if (previous is not null && Follows(part.Relative, previous.Parents, part.Version)) return Done("kept_both", "ancestor_kept");
      if (local?.Hash == file.Hash) { Remember(); return Done("already_present", null); }
      if (local is not null)
      {
        if (previous is null || previous.Hash != local.Hash || previous.Pending || !Follows(part.Relative, part.Parents, previous.Version)) return Done("kept_both", "existing_file_kept");
        RetainFile(local);
      }
      CloudFolderDisk.WriteFile(copy, part.Relative, file, local?.Hash, permission.IsCurrent);
      Remember();
      return Done("applied", local is null ? null : "newer_version");
    }
    catch (CloudFailure error) { return Done("waiting", error.Code); }
  }

  private bool AdoptStream(string path, string version, IReadOnlyList<string> parents, long createdAt, string hash, long bytes, string origin)
  {
    if (CloudFolderDisk.Inspect(copy, path) is not { } file || file.Hash != hash || file.Bytes != bytes || !state.Files.TryGetValue(path, out var row)) return false;
    row.Hash = hash; row.Bytes = bytes; row.Mtime = MtimeOf(path); row.Version = version; row.Parents = parents.ToList(); row.CreatedAt = createdAt;
    row.RawHash = hash; row.RawBytes = bytes; row.OriginDevice = origin.ToLowerInvariant(); row.Imported = true; row.Archived = false; row.Pending = false;
    return true;
  }
}
