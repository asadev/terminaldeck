using System.Diagnostics;
using TerminalDeck.Core.Storage;

namespace TerminalDeck.Platform.Windows.Tests;

public sealed class PrivateDirectoryLinkTests
{
  [Fact]
  public void A_data_folder_behind_a_junction_opens_and_a_junction_inside_it_is_refused()
  {
    var root = RealFolder.Of(Path.Combine(Path.GetTempPath(), "td-junction-" + Guid.NewGuid().ToString("N")));
    var real = Directory.CreateDirectory(Path.Combine(root, "other disk", "data")).FullName; var link = Path.Combine(root, "data"); var planted = Directory.CreateDirectory(Path.Combine(root, "planted")).FullName;
    var inner = Path.Combine(real, "hooks");
    try
    {
      Junction(link, real);
      var data = AppDataRoot.FromArguments(["--user-data-dir", link]);
      Assert.Equal(real, data.DirectoryPath);
      WindowsPrivateDirectory.Ensure(Path.Combine(data.DirectoryPath, "keeper")); Assert.True(Directory.Exists(Path.Combine(real, "keeper")));
      Assert.Throws<IOException>(() => WindowsPrivateDirectory.Ensure(Path.Combine(link, "keeper"))); // only the real place is used
      Junction(inner, planted);
      Assert.Throws<IOException>(() => WindowsPrivateDirectory.Ensure(Path.Combine(data.DirectoryPath, "hooks", "private")));
      Assert.Empty(Directory.EnumerateFileSystemEntries(planted));
    }
    finally { foreach (var path in new[] { inner, link }) if (Directory.Exists(path)) Directory.Delete(path); Directory.Delete(root, true); }
  }
  private static void Junction(string link, string target)
  {
    using var process = Process.Start(new ProcessStartInfo("cmd.exe", $"/c mklink /J \"{link}\" \"{target}\"") { CreateNoWindow = true, UseShellExecute = false, RedirectStandardOutput = true })!;
    process.WaitForExit(); Assert.Equal(0, process.ExitCode);
  }
}
