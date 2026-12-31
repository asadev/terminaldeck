using System.Text.Json.Nodes;
using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class W31LbRootPlacementTests
{
  [Fact]
  public async Task A_project_moved_while_closed_forgets_agreement_with_its_former_folder()
  {
    using var f = new CloudFolderFixture();
    var key = CloudProjectFoldersRules.Key("moved-project"); var path = key + "/notes/plan.md";
    var state = Path.Combine(f.Base, "state"); var first = Path.Combine(f.Base, "first"); var second = Path.Combine(f.Base, "second");
    CloudFolderFixture.WriteAt(first, "notes/plan.md", "first", f.Clock.Ms);
    Directory.CreateDirectory(second);
    CloudFolderOwner Open(string folder) => new(f.DeviceA, Path.Combine(f.Base, "unused"), state, f.Keeper("roots"), () => true,
      CloudFileKind.ProjectFolders, () => 500_000_000_000, () => f.Clock.Ms, roots: new CloudFolderRoots(new Dictionary<string, string> { [key] = folder }));
    var a = Open(first); a.MarkCloudRead(); await f.Settle(a);
    Assert.NotNull(JsonNode.Parse(File.ReadAllText(Path.Combine(state, "folder.json")))!["Base"]![path]);
    a = Open(first); a.MarkCloudRead();
    Assert.NotNull(JsonNode.Parse(File.ReadAllText(Path.Combine(state, "folder.json")))!["Base"]![path]);
    a = Open(second); a.MarkCloudRead();
    Assert.Null(JsonNode.Parse(File.ReadAllText(Path.Combine(state, "folder.json")))!["Base"]![path]);
    // A folder chosen while open has the same invalidation.
    CloudFolderFixture.WriteAt(second, "notes/plan.md", "second", f.Clock.Ms + 10_000);
    await f.Settle(a); a.SetRoots(new Dictionary<string, string> { [key] = first }); a.MarkCloudRead();
    Assert.Null(JsonNode.Parse(File.ReadAllText(Path.Combine(state, "folder.json")))!["Base"]![path]);
  }
}
