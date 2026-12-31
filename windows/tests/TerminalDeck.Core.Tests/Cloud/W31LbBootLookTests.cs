using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class W31LbBootLookTests
{
  [Fact]
  public async Task The_existing_capture_reports_its_hourly_work_without_an_extra_timer()
  {
    using var f = new CloudFolderFixture(); var lines = new List<string>(); var root = Path.Combine(f.Base, "project");
    Directory.CreateDirectory(root); File.WriteAllText(Path.Combine(root, "CLAUDE.md"), "rules");
    var adapter = new CloudBootFilesAdapter(new CloudMemorySlot(), Path.Combine(f.Base, "retained"), f.DeviceA,
      () => new Dictionary<string, string> { ["p"] = root }, () => f.Clock.Ms, log: lines.Add);
    adapter.FeedRead(); (await adapter.CaptureAsync(() => f.Clock.Ms, default)).Commit();
    Assert.Contains("visited 1 of 1 folders, 1 files compared", Assert.Single(lines));
    f.Clock.Advance(30_000); (await adapter.CaptureAsync(() => f.Clock.Ms, default)).Commit(); Assert.Single(lines);
    f.Clock.Advance(3_600_000); (await adapter.CaptureAsync(() => f.Clock.Ms, default)).Commit();
    Assert.Equal(2, lines.Count); Assert.Contains("no files needed a comparison", lines[1]);
  }
}
