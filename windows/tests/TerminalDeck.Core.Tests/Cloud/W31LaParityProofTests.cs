using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class W31LaParityProofTests
{
  [Theory]
  [InlineData("deployment-history")]
  [InlineData("routine-report-history")]
  public void HistorySourcesAreNotAdmittedToTheWindowsSavedPasswordList(string source)
  {
    Assert.DoesNotContain(source, CloudSecretsDomains.Sources.Keys);
    Assert.False(CloudSecretsDomains.Admitted(source, CloudSecretsDomains.App));
    Assert.DoesNotContain(typeof(ICloudShelfSealedSource).Assembly.GetTypes(), type => !type.IsInterface && typeof(ICloudShelfSealedSource).IsAssignableFrom(type));
  }

  [Fact]
  public void MemoryTransportRetainsTheNotesAuthorSourceAndReplacementLink()
  {
    var table = DeckMemoryCloudSchema.Table("notes");
    var cells = table.Columns.Select(column => column switch
    {
      "id" => DeckMemoryCell.Integer(1), "path" => DeckMemoryCell.Text("notes/example.md"),
      "title" => DeckMemoryCell.Text("The helper's title"), "source" => DeckMemoryCell.Text("helper"),
      "author" => DeckMemoryCell.Text("helper"), "supersedes" => DeckMemoryCell.Integer(2), _ => DeckMemoryCell.Null
    }).ToArray();
    var decoded = CloudMemoryFormat.DecodeRow(CloudMemoryFormat.RowBody(table, cells));
    Assert.Equal("helper", decoded.Cells[table.Index("source")].Value);
    Assert.Equal("helper", decoded.Cells[table.Index("author")].Value);
    Assert.Equal(2, decoded.Cells[table.Index("supersedes")].AsInteger);
  }
}
