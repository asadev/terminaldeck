using System.Security.Principal;

namespace TerminalDeck.Core.Storage;

// A person may keep the app's data folder, or their whole user folder, behind a folder link (a junction to another
// disk, a symbolic link). The app works out the folder's real place ONCE at the start and uses only that one, so every
// later "this is a link" check still refuses what it is there for: a link planted INSIDE the data folder.
public static class RealFolder
{
  // The real place of a folder; the same text when no link is on the way, when a link leads nowhere (its disk is not
  // connected) or when the folder behind it belongs to somebody else. Then the start refuses it as before.
  public static string Of(string path)
  {
    var original = Path.TrimEndingDirectorySeparator(Path.GetFullPath(path));
    try
    {
      var current = original;
      for (var links = 0; links < 32; links++)
      {
        if (Followed(current) is not { } next) return links == 0 || Own(current) ? current : original;
        current = next;
      }
    }
    catch (Exception error) when (error is IOException or UnauthorizedAccessException or ArgumentException or System.Security.SecurityException)
    { System.Diagnostics.Trace.WriteLine("Data folder: its real place could not be read."); }
    return original;
  }

  // The path with its first link replaced by where that link leads, or null when it holds no link.
  private static string? Followed(string path)
  {
    var parts = new Stack<DirectoryInfo>();
    for (var part = new DirectoryInfo(path); part is not null; part = part.Parent) parts.Push(part);
    foreach (var part in parts)
    {
      if ((part.Exists || part.LinkTarget is not null) && part.LinkTarget is not null)
      {
        if (part.ResolveLinkTarget(returnFinalTarget: false) is not DirectoryInfo { Exists: true } target) throw new IOException("The folder link leads nowhere.");
        var rest = Path.GetRelativePath(part.FullName, path);
        return Path.TrimEndingDirectorySeparator(Path.GetFullPath(rest == "." ? target.FullName : Path.Combine(target.FullName, rest)));
      }
    }
    return null;
  }

  // A folder that is not there yet is made by the app itself, for this user only.
  private static bool Own(string path)
  {
    if (!OperatingSystem.IsWindows() || !Directory.Exists(path)) return true;
    using var identity = WindowsIdentity.GetCurrent();
    var owner = new DirectoryInfo(path).GetAccessControl(System.Security.AccessControl.AccessControlSections.Owner).GetOwner(typeof(SecurityIdentifier)) as SecurityIdentifier;
    // Windows names the Administrators group as the owner of what an administrator makes.
    if (owner is null) return false;
    var name = owner.Value;
    return owner == identity.User || owner.IsWellKnown(WellKnownSidType.BuiltinAdministratorsSid) && identity.Claims.Any(claim => claim.Value == name);
  }
}
