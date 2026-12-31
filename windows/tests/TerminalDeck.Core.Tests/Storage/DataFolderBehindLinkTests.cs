using System.Diagnostics;
using TerminalDeck.Core.Accounts;
using TerminalDeck.Core.Storage;

namespace TerminalDeck.Core.Tests.Storage;

// A user folder or data folder moved to another disk with a folder link (a junction on Windows) left in its place.
public sealed class DataFolderBehindLinkTests : IDisposable
{
  private readonly string root = RealFolder.Of(Path.Combine(Path.GetTempPath(), "td-behind-link-" + Guid.NewGuid().ToString("N")));
  private string Folder(params string[] parts) => Directory.CreateDirectory(Path.Combine([root, .. parts])).FullName;
  private static void Link(string link, string target)
  {
    if (!OperatingSystem.IsWindows()) { Directory.CreateSymbolicLink(link, target); return; }
    using var process = Process.Start(new ProcessStartInfo("cmd.exe", $"/c mklink /J \"{link}\" \"{target}\"") { CreateNoWindow = true, UseShellExecute = false, RedirectStandardOutput = true })!;
    process.WaitForExit(); Assert.Equal(0, process.ExitCode);
  }

  [Fact]
  public void The_real_place_is_used_and_an_ordinary_missing_or_dead_one_is_left_as_written()
  {
    var other = Folder("other disk", "person"); var link = Path.Combine(root, "person"); Link(link, other);
    Assert.Equal(Path.Combine(other, "data"), RealFolder.Of(Path.Combine(link, "data") + Path.DirectorySeparatorChar)); // not there yet
    Folder("other disk", "person", "data");
    Assert.Equal(Path.Combine(other, "data"), RealFolder.Of(Path.Combine(link, "data")));
    Link(Path.Combine(root, "second"), link); // a link to a link
    Assert.Equal(Path.Combine(other, "data"), RealFolder.Of(Path.Combine(root, "second", "data")));
    Assert.Equal(Path.Combine(root, "nothing", "here"), RealFolder.Of(Path.Combine(root, "nothing", "here")));
    var gone = Folder("gone"); var dead = Path.Combine(root, "dead"); Link(dead, gone); Directory.Delete(gone);
    Assert.Equal(Path.Combine(dead, "data"), RealFolder.Of(Path.Combine(dead, "data"))); // the start still refuses it
  }

  [Fact]
  public void The_installed_app_its_host_and_its_helpers_agree_on_one_place_and_one_name()
  {
    var profile = Path.Combine(root, "person"); Link(profile, Folder("other disk", "person"));
    var logical = Path.Combine(profile, "AppData", "Local", "TerminalDeckStable"); var real = Path.Combine(root, "other disk", "person", "AppData", "Local", "TerminalDeckStable");
    var before = AppDataRoot.Installed(logical, profile).NamespaceId;
    var app = StableChannel.Resolve(null, profile);
    Assert.Equal(real, app.DirectoryPath); Assert.Equal(before, app.NamespaceId);
    foreach (var given in new[] { real, logical }) { var host = StableChannel.Resolve(given, profile); Assert.Equal(real, host.DirectoryPath); Assert.Equal(before, host.NamespaceId); }
    Assert.Equal(before, AppDataRoot.Installed(real, profile).NamespaceId);
    Assert.True(InstalledDataRoot.IsInstalledPath(real, profile)); Assert.True(InstalledDataRoot.IsInstalledPath(logical, profile));
    Assert.Throws<ArgumentException>(() => StableChannel.Resolve(Path.Combine(profile, "elsewhere"), profile));
    var id = Guid.NewGuid().ToString("N"); var home = AccountHomes.Resolve(app, "claude", id, profile, stableInstall: true);
    Assert.Equal(Path.Combine(real, "accounts", id, "claude"), home); Assert.Equal("created", ClaudeFirstRun.Prepare(home));
    var own = AccountHomes.Resolve(app, "claude", AccountHomes.ExistingLogin, profile, stableInstall: true);
    Assert.False(AccountEnvironment.Apply("claude", own, new Dictionary<string, string> { ["USERPROFILE"] = profile }).ContainsKey("CLAUDE_CONFIG_DIR"));
  }

  [Fact]
  public void A_link_inside_the_data_folder_is_still_refused()
  {
    var link = Path.Combine(root, "data"); Link(link, Folder("other disk", "data"));
    var id = Guid.NewGuid().ToString("N"); var data = RealFolder.Of(link); Directory.CreateDirectory(Path.Combine(data, "accounts"));
    Link(Path.Combine(data, "accounts", id), Folder("planted"));
    Assert.Equal("unsafe-path", ClaudeFirstRun.Prepare(Path.Combine(data, "accounts", id, "claude")));
    Assert.Empty(Directory.EnumerateFileSystemEntries(Path.Combine(root, "planted")));
  }

  public void Dispose()
  {
    if (!Directory.Exists(root)) return;
    // Take the links away first: a recursive delete must never walk through one.
    void Unlink(string folder) { foreach (var child in new DirectoryInfo(folder).GetDirectories()) if (child.LinkTarget is not null) child.Delete(); else Unlink(child.FullName); }
    Unlink(root); Directory.Delete(root, true);
  }
}
