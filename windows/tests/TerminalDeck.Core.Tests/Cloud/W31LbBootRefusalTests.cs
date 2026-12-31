using System.Text;
using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class W31LbBootRefusalTests
{
  [Fact]
  public async Task A_bad_instruction_record_names_its_reason_and_does_not_refuse_the_next_file()
  {
    using var f = new CloudFolderFixture(); var source = CloudBootFilesFormat.SourceId(CloudBootFilesPlaceKind.Project, "project");
    Directory.CreateDirectory(Path.Combine(f.Base, "project"));
    var adapter = new CloudBootFilesAdapter(new CloudMemorySlot(), Path.Combine(f.Base, "retained"), f.DeviceB,
      () => new Dictionary<string, string> { ["project"] = Path.Combine(f.Base, "project") }, () => f.Clock.Ms);
    adapter.FeedRead();
    IReadOnlyList<CloudOperation> Records(string path) => CloudBootFilesFormat.Records(Guid.NewGuid().ToString("D"), "file/" + source + "/" + path,
      source, Guid.NewGuid().ToString("D"), [], Encoding.UTF8.GetBytes("rules"), f.DeviceA, f.Clock.Ms, "project", "primary");
    var bad = Records("CLAUDE.md")[0] with { PayloadHash = new string('0', 64) };
    await Assert.ThrowsAsync<CloudFailure>(() => adapter.ApplyAsync(bad, new(f.DeviceA, 1, null, false), default));
    await adapter.SettleAsync(default);
    Assert.Contains(adapter.Lines, line => line.Kind == "refused" && line.Why.Contains("fingerprint", StringComparison.Ordinal));
    foreach (var op in Records("AGENTS.md")) await adapter.ApplyAsync(op, new(f.DeviceA, 2, null, false), default);
    await adapter.SettleAsync(default);
    Assert.Equal("rules", File.ReadAllText(Path.Combine(f.Base, "project", "AGENTS.md")));
  }
}
