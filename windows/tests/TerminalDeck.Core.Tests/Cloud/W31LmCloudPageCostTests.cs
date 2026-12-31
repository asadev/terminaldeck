using System.Collections;
using TerminalDeck.App.Views.Settings;
using TerminalDeck.Core.Cloud;
using Xunit.Abstractions;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class W31LmCloudPageCostTests(ITestOutputHelper output)
{
  private sealed class Rows(int count) : IReadOnlyList<CloudContentsRow>
  {
    public int Visits;
    public int Count => count;
    public CloudContentsRow this[int index] => new(index.ToString(), CloudContentsKind.Memory, "Note", [], 1, null, null, CloudItemState.InSync);
    public IEnumerator<CloudContentsRow> GetEnumerator()
    {
      for (var i = 0; i < Count; i++) { Visits++; yield return this[i]; }
    }
    IEnumerator IEnumerable.GetEnumerator() => GetEnumerator();
  }
  private sealed class Source(Rows rows) : ICloudContentsSource
  {
    public int Calls;
    public CloudContentsKind Kind => CloudContentsKind.Memory;
    public ICloudDeleteOwning? Removals => null;
    public CloudDeleteItem DeleteItem(CloudContentsRow row) => new(row.Id, "memory", row.Name);
    public Task<IReadOnlyList<CloudContentsRow>> RowsAsync(CancellationToken cancel) { Calls++; cancel.ThrowIfCancellationRequested(); return Task.FromResult<IReadOnlyList<CloudContentsRow>>(rows); }
    public Task<CloudOpenedItem?> OpenAsync(CloudContentsRow row, CancellationToken cancel) => Task.FromResult<CloudOpenedItem?>(null);
  }

  [Fact]
  public async Task One_explicit_refresh_reads_every_row_once_and_preview_access_and_release_do_not_read_again()
  {
    var rows = new Rows(100_001); var source = new Source(rows);
    var contents = new CloudContents(() => false, () => new(CloudDeleteBy.Person, "device", "Test PC", null, null, 1, "action"));
    contents.Register(source);
    var reader = new YourCloudPageRead(contents);
    var snapshot = await reader.RefreshAsync();
    Assert.NotNull(snapshot); Assert.Equal(100_001, snapshot.Rows.Count);
    Assert.Equal(1, source.Calls); Assert.Equal(100_001, rows.Visits);
    for (var i = 0; i < 100; i++) Assert.Same(reader.LastKnown, reader.LastKnown);
    reader.Release(); Assert.Null(reader.LastKnown);
    Assert.Equal(1, source.Calls); Assert.Equal(100_001, rows.Visits);
    output.WriteLine($"One refresh: provider calls={source.Calls}; source rows visited={rows.Visits}; retained rows={snapshot.Rows.Count}; extra reads for 100 preview accesses and release=0");
  }
}
