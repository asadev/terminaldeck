using System.Text;
using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class W31LfKeyLinkTests : IDisposable
{
  private readonly string root = Path.Combine(Path.GetTempPath(), "td-key-alias-" + Guid.NewGuid().ToString("N"));
  private string Project => Path.Combine(root, "project");
  private string Target => Path.Combine(root, "own", "value");
  public W31LfKeyLinkTests()
  {
    Directory.CreateDirectory(Project); Directory.CreateDirectory(Path.GetDirectoryName(Target)!);
    File.WriteAllText(Target, "FIXTURE=one\n");
  }
  private void CreateLeafLink() => File.CreateSymbolicLink(Path.Combine(Project, ".env"), Target);
  public void Dispose() => Directory.Delete(root, true);

  [Fact]
  public void An_ordinary_new_key_file_still_round_trips()
  {
    CloudProjectSecretFilesDisk.Write(Project, ".env.new", "FIXTURE=normal\n"u8.ToArray(), null, 1_800_000_000_000);
    var found = CloudProjectSecretFilesDisk.Read(Project, ".env.new");
    Assert.Null(found.Blocked); Assert.NotNull(found.Bytes);
  }

  [Fact]
  public void An_eligible_leaf_link_is_read_walked_and_updated_without_replacing_the_link()
  {
    CreateLeafLink();
    var before = Encoding.UTF8.GetBytes("FIXTURE=one\n");
    Assert.Equal(before, CloudProjectSecretFilesDisk.Read(Project, ".env").Bytes);
    Assert.Equal(before, Assert.Single(CloudProjectSecretFilesDisk.Walk(Project, 1_800_000_000_000)).Data);
    var after = Encoding.UTF8.GetBytes("FIXTURE=two\n");
    CloudProjectSecretFilesDisk.Write(Project, ".env", after, before, 1_800_000_000_000);
    Assert.Equal(Target, new FileInfo(Path.Combine(Project, ".env")).LinkTarget);
    Assert.Equal(after, File.ReadAllBytes(Target));
    Assert.Equal(after, CloudProjectSecretFilesDisk.Read(Project, ".env").Bytes);
  }

  [Fact]
  public void A_delete_removes_only_the_link_and_a_changed_target_is_kept()
  {
    CreateLeafLink();
    Assert.Equal(CloudProjectSecretFilesDisk.Unlinked.Kept, CloudProjectSecretFilesDisk.UnlinkExactly(Project, ".env", "different"u8.ToArray()));
    Assert.Equal(CloudProjectSecretFilesDisk.Unlinked.Removed, CloudProjectSecretFilesDisk.UnlinkExactly(Project, ".env", File.ReadAllBytes(Target)));
    Assert.True(File.Exists(Target)); Assert.Null(new FileInfo(Path.Combine(Project, ".env")).LinkTarget);
  }

  [Fact]
  public void A_retargeted_link_uses_current_bytes_and_a_linked_folder_is_never_entered()
  {
    CreateLeafLink();
    var before = CloudProjectSecretFilesDisk.Read(Project, ".env").Bytes;
    var other = Path.Combine(root, "own", "other"); File.WriteAllText(other, "FIXTURE=new\n");
    File.Delete(Path.Combine(Project, ".env")); File.CreateSymbolicLink(Path.Combine(Project, ".env"), other);
    Assert.Equal(File.ReadAllBytes(other), CloudProjectSecretFilesDisk.Read(Project, ".env").Bytes);
    Assert.Throws<CloudProjectSecretFilesDisk.Refused>(() => CloudProjectSecretFilesDisk.Write(Project, ".env", "replacement"u8.ToArray(), before, 1));
    Directory.CreateSymbolicLink(Path.Combine(Project, "keys"), Path.Combine(root, "own"));
    File.WriteAllText(Path.Combine(root, "own", ".env"), "FIXTURE=folder\n");
    Assert.Equal("link", CloudProjectSecretFilesDisk.Read(Project, "keys/.env").Blocked);
    Assert.Equal(".env", Assert.Single(CloudProjectSecretFilesDisk.Walk(Project, 1_800_000_000_000)).Path);
    Assert.Equal(CloudProjectSecretFilesDisk.Unlinked.Kept, CloudProjectSecretFilesDisk.UnlinkExactly(Project, "keys/.env", "FIXTURE=folder\n"u8.ToArray()));
    Assert.Throws<CloudProjectSecretFilesDisk.Refused>(() => CloudProjectSecretFilesDisk.Write(Project, "keys/.env", "replacement"u8.ToArray(), "FIXTURE=folder\n"u8.ToArray(), 1));
  }
}
