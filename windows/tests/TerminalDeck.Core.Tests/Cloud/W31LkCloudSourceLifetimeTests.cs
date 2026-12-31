using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class W31LkCloudSourceLifetimeTests : IDisposable
{
  private readonly string root = Path.Combine(Path.GetTempPath(), "td-cloud-lifetime-" + Guid.NewGuid().ToString("N"));
  public void Dispose() { if (Directory.Exists(root)) Directory.Delete(root, true); }

  [Fact]
  public async Task Instruction_file_routes_are_page_details_and_are_released_with_the_page()
  {
    Directory.CreateDirectory(root); File.WriteAllText(Path.Combine(root, "CLAUDE.md"), "Fixture instructions.");
    var source = new CloudBootFilesContentsSource(() => [new("project:fixture", CloudBootFilesPlaceKind.Project, root, "Fixture")]);
    var row = Assert.Single(await source.RowsAsync(default));
    Assert.Equal("Fixture instructions.", await source.TextAsync(row, default));
    source.ReleasePageDetails(); Assert.Null(await source.TextAsync(row, default));
  }

  [Fact]
  public async Task A_late_conversation_listing_cannot_repopulate_released_routes()
  {
    var later = false;
    var answer = new TaskCompletionSource<IReadOnlyList<CloudSessionsRead.Row>>(TaskCreationOptions.RunContinuationsAsynchronously);
    CloudSessionsRead.Row saved = new("ref", Name: "Kept", Readable: true);
    var source = new CloudSessionsContentsSource(_ => later ? answer.Task : Task.FromResult<IReadOnlyList<CloudSessionsRead.Row>>([saved]));
    var row = Assert.Single(await source.RowsAsync(default)); later = true;
    var pending = source.RowsAsync(default); source.ReleasePageDetails(); answer.SetResult([saved]);
    Assert.Empty(await pending); Assert.Null(await source.OpenAsync(row, default));
  }
}
