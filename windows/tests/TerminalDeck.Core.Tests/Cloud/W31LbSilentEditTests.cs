using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class W31LbSilentEditTests
{
  [Fact]
  public async Task Same_size_same_time_edits_travel_once_and_follow_the_previous_version()
  {
    using var f = new CloudFolderFixture();
    var a = f.Mac("a", f.DeviceA); var b = f.Mac("b", f.DeviceB);
    var made = f.Clock.Ms;
    f.Write("a", "plan.md", "one", made); await f.Settle(a);
    var cursor = new CloudFolderCursor(); await f.Send(a, f.DeviceA, b, cursor);
    var previous = a.Core().CurrentVersion("plan.md")!;
    foreach (var text in new[] { "two", "six" })
    {
      f.Clock.Advance(120_000); f.Write("a", "plan.md", text, made);
      await a.SendNowAsync();
      var newest = a.Core().CurrentVersion("plan.md")!;
      Assert.NotEqual(previous.Version, newest.Version);
      Assert.Contains(previous.Version, newest.Parents);
      Assert.True(newest.CreatedAt > previous.CreatedAt);
      await f.Send(a, f.DeviceA, b, cursor);
      Assert.Equal(text, f.Text("b", "plan.md"));
      Assert.Equal(made, CloudFolderDisk.Modified(f.Folder("a"), "plan.md"));
      previous = newest;
    }
    var count = CloudFolderFixture.Journal(a).Count;
    await a.SendNowAsync(); await b.SendNowAsync();
    Assert.Equal(count, CloudFolderFixture.Journal(a).Count);
    Assert.Empty(CloudFolderFixture.Journal(b));
  }
}
