using System.Security.Cryptography;

namespace TerminalDeck.Core.Cloud;

public static partial class CloudFolderDisk
{
  public const long InMemoryBytes = 32L * 1_048_576;
  public sealed record Content(string Path, long Bytes, string Hash, long Modified);

  /// A plain file's fingerprint, with a bounded buffer and unchanged size/time on both sides of the read.
  public static Content? Inspect(string root, string relative)
  {
    try
    {
      if (ParentsOf(root, relative, false) != Parents.Ready || StampOf(root, relative) is not { } before) return null;
      var path = Full(root, relative);
      using var file = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, 1_048_576, FileOptions.SequentialScan);
      var hash = Convert.ToHexStringLower(SHA256.HashData(file));
      return file.Length == before.Bytes && StampOf(root, relative) == before ? new(path, before.Bytes, hash, before.Modified) : null;
    }
    catch (Exception e) when (e is IOException or UnauthorizedAccessException or ArgumentException) { return null; }
  }
  public static Content? InspectFile(string path) => Path.GetDirectoryName(path) is { } root ? Inspect(root, Path.GetFileName(path)) : null;
  public static Kind KindOf(string root, string relative)
  {
    try
    {
      if (Attributes(Full(root, relative)) is not { } attributes)
        return ParentsOf(root, relative, false) is Parents.Ready or Parents.Missing ? Kind.Absent : Kind.Blocked;
      return (attributes & (FileAttributes.Directory | FileAttributes.ReparsePoint)) == 0 && ParentsOf(root, relative, false) == Parents.Ready ? Kind.File : Kind.Blocked;
    }
    catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return Kind.Blocked; }
  }

  /// Durable streamed copy. The source fingerprint and the destination's expected bytes are verified before adoption.
  public static void WriteFile(string root, string relative, Content source, string? expecting, Func<bool>? permitted = null)
  {
    if (ParentsOf(root, relative, true) != Parents.Ready) throw new CloudFailure("unsafe_configuration");
    var target = Full(root, relative);
    var temporary = Path.Combine(Path.GetDirectoryName(target)!, ".td-cloud-stream-" + Guid.NewGuid().ToString("N"));
    try
    {
      using (var input = new FileStream(source.Path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, 1_048_576, FileOptions.SequentialScan))
      using (var output = new FileStream(temporary, FileMode.CreateNew, FileAccess.Write, FileShare.None, 1_048_576, FileOptions.SequentialScan))
      { input.CopyTo(output, 1_048_576); output.Flush(true); }
      if (InspectFile(temporary) is not { } copied || copied.Bytes != source.Bytes || copied.Hash != source.Hash) throw new CloudFailure("version_changed");
      if (permitted?.Invoke() == false) throw new CloudFailure("version_changed");
      var kind = KindOf(root, relative);
      if (kind == Kind.Blocked) throw new CloudFailure("unsafe_configuration");
      if (kind == Kind.Absent)
      {
        if (expecting is not null) throw new CloudFailure("version_changed");
        File.Move(temporary, target, false);
      }
      else
      {
        if (expecting is null || Inspect(root, relative)?.Hash != expecting) throw new CloudFailure("version_changed");
        ReplaceExpected(temporary, target, expecting, source.Hash, permitted);
      }
      if (Inspect(root, relative) is not { } written || written.Bytes != source.Bytes || written.Hash != source.Hash) throw new CloudFailure("checksum_mismatch");
    }
    catch (Exception e) when (e is IOException or UnauthorizedAccessException) { throw new CloudFailure("unavailable"); }
    finally
    {
      try { if (File.Exists(temporary)) File.Delete(temporary); }
      catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
    }
  }
  public static void RemoveFile(string root, string relative, string expecting, Func<bool>? permitted = null)
  {
    if (permitted?.Invoke() == false || Inspect(root, relative)?.Hash != expecting) throw new CloudFailure("version_changed");
    var target = Full(root, relative);
    var aside = Path.Combine(Path.GetDirectoryName(target)!, ".td-cloud-gone-" + Guid.NewGuid().ToString("N"));
    try
    {
      File.Move(target, aside, false);
      if (InspectFile(aside)?.Hash == expecting && permitted?.Invoke() != false) File.Delete(aside);
      else
      {
        try { File.Move(aside, target, false); }
        catch (IOException) { if (!File.Exists(aside)) throw new CloudFailure("version_changed"); }
        throw new CloudFailure("version_changed");
      }
    }
    catch (Exception e) when (e is IOException or UnauthorizedAccessException) { throw new CloudFailure("unavailable"); }
    if (KindOf(root, relative) != Kind.Absent) throw new CloudFailure("version_changed");
  }

  private static void ReplaceExpected(string staged, string target, string expecting, string incomingHash, Func<bool>? permitted)
  {
    var folder = Path.GetDirectoryName(target)!;
    var backup = Path.Combine(folder, ".td-cloud-old-" + Guid.NewGuid().ToString("N"));
    File.Replace(staged, target, backup, true);
    if (InspectFile(backup)?.Hash == expecting && permitted?.Invoke() != false) { File.Delete(backup); return; }
    // A save or checkout landed after the comparison. Put its bytes back; never discard an unexpected third save.
    var undone = Path.Combine(folder, ".td-cloud-new-" + Guid.NewGuid().ToString("N"));
    try
    {
      File.Replace(backup, target, undone, true);
      if (InspectFile(undone)?.Hash == incomingHash) File.Delete(undone);
    }
    catch (Exception e) when (e is IOException or UnauthorizedAccessException)
    { throw new CloudFailure("version_changed"); } // Backup and any displaced bytes stay on disk for recovery.
    throw new CloudFailure("version_changed");
  }
}
