using TerminalDeck.App.Views.Settings;
using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class W31LkCloudResultTests
{
  [Fact]
  public void Only_the_owners_returned_rows_lose_their_marks_before_the_next_read()
  {
    var first = new CloudContentsRow("a", CloudContentsKind.Memory, "First", [], 1, null, null, CloudItemState.NotOnThisPc);
    var second = first with { Id = "b", Name = "Second" };
    var page = new CloudContentsSnapshot([new(CloudContentsKind.Memory, "Memory", 2, true, true)], [first, second], 0);
    var result = new CloudContentsResult(1, "1 item could not be changed.") { ChangedRows = [first with { State = CloudItemState.InSync }] };
    var shown = YourCloudRules.ApplyResult(page, result);
    Assert.Equal(CloudItemState.InSync, shown.Rows[0].State);
    Assert.Equal(CloudItemState.NotOnThisPc, shown.Rows[1].State);
    Assert.True(YourCloudRules.For(shown.Places[0], [shown.Rows[0]]).BinEverywhere);
    Assert.True(YourCloudRules.For(shown.Places[0], [shown.Rows[1]]).BringBack);
    Assert.Equal(CloudItemState.NotOnThisPc, page.Rows[0].State);
  }
}
