using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class W31LbAbsentDeleteTests
{
  [Fact]
  public async Task A_failed_everywhere_delete_never_recreates_a_file_already_removed_here()
  {
    using var f = new CloudFolderFixture();
    var owner = f.Mac("a", f.DeviceA);
    f.Write("a", "gone.md", "kept in Cloud"); f.Write("a", "stay.md", "stay");
    await f.Settle(owner);
    f.Remove("a", "gone.md"); await f.Settle(owner);
    Assert.Equal(CloudLocalMark.NotOnThisPc, owner.LocalMark("gone.md"));
    owner.CrashPointForTests = point => { if (point == "press:afterBin") throw new CloudFailure("unavailable"); };
    await Assert.ThrowsAsync<CloudFailure>(() => owner.DeleteItemsAsync([new("gone.md", "folder", "gone.md")], CloudDeleteScope.Everywhere, owner.PersonActor()));
    Assert.Null(f.Text("a", "gone.md"));
    Assert.Equal(CloudLocalMark.NotOnThisPc, owner.LocalMark("gone.md"));
    owner.CrashPointForTests = null;
    await owner.LookAsync();
    Assert.Null(f.Text("a", "gone.md"));
    Assert.NotNull(owner.Core().CurrentVersion("gone.md"));
  }
}
