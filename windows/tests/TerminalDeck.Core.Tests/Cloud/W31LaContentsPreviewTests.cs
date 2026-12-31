using System.Reflection;
using TerminalDeck.App.Views.Settings;
using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class W31LaContentsPreviewTests : IDisposable
{
  private readonly string root = Path.Combine(Path.GetTempPath(), "td-cloud-preview-" + Guid.NewGuid().ToString("N"));
  public void Dispose() { if (Directory.Exists(root)) Directory.Delete(root, true); }
  private static CloudContents Contents() => new(() => true, () => new(CloudDeleteBy.Person, "device", "PC", null, null, 1, "group"));
  private void Bind(CloudContents contents, string subject, Func<string?> current)
  {
    var method = typeof(CloudContents).GetMethod("BindAccount"); Assert.NotNull(method);
    method.Invoke(contents, [subject, root, current]);
  }
  private static async Task<CloudContentsSnapshot?> Load(YourCloudPageRead reader)
  {
    var method = typeof(YourCloudPageRead).GetMethod("LoadPreviewAsync", BindingFlags.Instance | BindingFlags.NonPublic);
    Assert.NotNull(method);
    return await (Task<CloudContentsSnapshot?>)method.Invoke(reader, [CancellationToken.None])!;
  }
  private static CloudContentsSnapshot Page() => new([new(CloudContentsKind.Memory, "Memory", 1, true, true)],
    [new("note", CloudContentsKind.Memory, "A note", ["Project"], 12, "PC", 40, CloudItemState.InSync)], 3);

  [Fact]
  public async Task Leaving_drops_the_memory_lists_but_the_same_account_can_read_its_disk_preview()
  {
    var contents = Contents(); Bind(contents, "account-a", () => "account-a");
    var reader = new YourCloudPageRead(contents, _ => Task.FromResult(Page()));
    await reader.RefreshAsync(); reader.Release();
    Assert.Null(reader.LastKnown); var reopened = new YourCloudPageRead(contents); Assert.Null(reopened.LastKnown);
    Assert.Equal("A note", Assert.Single((await Load(reopened))!.Rows).Name);
    Assert.True(File.Exists(Path.Combine(root, "your-cloud-preview.json")));
  }

  [Fact]
  public async Task ANewReaderAfterRestartLoadsOnlyAReadOnlyPreviewOfItsOwnAccount()
  {
    var first = Contents(); Bind(first, "account-a", () => "account-a");
    await new YourCloudPageRead(first, _ => Task.FromResult(Page())).RefreshAsync();
    var reopened = Contents(); Bind(reopened, "account-a", () => "account-a");
    var preview = await Load(new YourCloudPageRead(reopened));
    Assert.NotNull(preview); Assert.Equal("A note", Assert.Single(preview.Rows).Name);
    Assert.False(preview.Rows[0].CanOpen); Assert.Equal(0, preview.BinCount);
    Assert.All(preview.Places, p => { Assert.False(p.CanBinCloud); Assert.False(p.CanBinEverywhere); });
    var other = Contents(); Bind(other, "account-b", () => "account-b");
    Assert.Null(await Load(new YourCloudPageRead(other)));
  }

  [Fact]
  public async Task AStaleReaderCannotOpenOrPublishAfterTheSignedInSubjectChanges()
  {
    string? current = "account-a";
    var contents = Contents(); Bind(contents, "account-a", () => current);
    var reader = new YourCloudPageRead(contents, _ => Task.FromResult(Page()));
    await reader.RefreshAsync(); current = "account-b";
    Assert.Null(reader.LastKnown); Assert.Null(await reader.RefreshAsync());
    Assert.Equal(0, (await contents.RemoveEverywhereAsync(Page().Rows)).Done);
    Assert.Null(await contents.OpenAsync(Page().Rows[0]));
    Assert.Null(await Load(new YourCloudPageRead(contents)));
  }

  [Theory]
  [InlineData("null")]
  [InlineData("{\"Places\":null,\"Rows\":null,\"BinCount\":0}")]
  public async Task AnIncompleteSavedPreviewDoesNotPreventTheLiveRead(string snapshot)
  {
    var contents = Contents(); Bind(contents, "account-a", () => "account-a");
    Directory.CreateDirectory(root);
    File.WriteAllText(Path.Combine(root, "your-cloud-preview.json"), "{\"Version\":1,\"Subject\":\"account-a\",\"Snapshot\":" + snapshot + "}");
    var reader = new YourCloudPageRead(contents, _ => Task.FromResult(Page()));
    Assert.Null(await Load(reader));
    Assert.NotNull(await reader.RefreshAsync());
  }
}
