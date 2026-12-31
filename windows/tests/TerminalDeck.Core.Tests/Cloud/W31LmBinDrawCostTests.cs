using System.Collections;
using TerminalDeck.App.Views.Settings;
using TerminalDeck.Core.Cloud;
using Xunit.Abstractions;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class W31LmBinDrawCostTests(ITestOutputHelper output)
{
  private sealed class Rows(int count) : IReadOnlyList<CloudBinLine>
  {
    public int Visits;
    public int Count => count;
    public CloudBinLine this[int index] => new(index.ToString(), [CloudContentsKind.Memory], "Note", index, "Test PC", false, 1);
    public IEnumerator<CloudBinLine> GetEnumerator()
    {
      for (var i = 0; i < Count; i++) { Visits++; yield return this[i]; }
    }
    IEnumerator IEnumerable.GetEnumerator() => GetEnumerator();
  }

  [Fact]
  public async Task A_draw_filters_and_sorts_the_bin_once_and_keeps_every_row()
  {
    var rows = new Rows(2_000);
    var rules = new CloudBinRules(_ => Task.FromResult<IReadOnlyList<CloudBinLine>>(rows),
      _ => Task.FromResult(new CloudContentsResult(0)), _ => Task.FromResult(new CloudContentsResult(0)));
    await rules.RefreshAsync();
    var view = rules.View();
    output.WriteLine($"One Bin draw: input rows={rows.Count}; row visits={rows.Visits}; shown rows={view.Lines.Count}");
    Assert.Equal(2_000, rows.Visits); Assert.Equal(2_000, view.Lines.Count);
    Assert.Equal("1999", view.Lines[0].Id); Assert.Equal("0", view.Lines[^1].Id);
    Assert.Null(view.EmptyLine); Assert.False(view.IsEmpty);
    rows.Visits = 0; rules.Search = "not present";
    view = rules.View();
    Assert.Equal(2_000, rows.Visits); Assert.Empty(view.Lines);
    Assert.Equal(CloudBinRules.NoMatch, view.EmptyLine); Assert.True(view.IsEmpty);
  }
}
