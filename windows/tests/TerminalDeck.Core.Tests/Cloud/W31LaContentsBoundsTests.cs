using System.Text;
using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class W31LaContentsBoundsTests : IDisposable
{
  private readonly string root = Path.Combine(Path.GetTempPath(), "td-title-prefix-" + Guid.NewGuid().ToString("N"));
  public void Dispose() { if (Directory.Exists(root)) Directory.Delete(root, true); }
  [Fact]
  public async Task ALongNoteUsesItsTitlePrefixAndBoundsEachDisplayField()
  {
    var memory = FileDeckMemoryStore.At(root);
    memory.WriteFile("notes/example.md", Encoding.UTF8.GetBytes("# The first title\n" + new string('x', 2 * 1024 * 1024)));
    var provider = new CloudMemoryContentsSource(memory);
    var row = Assert.Single(await provider.RowsAsync(default));
    Assert.Equal("The first title", row.Name);
    var inMemory = new InMemoryDeckMemoryStore(Guid.NewGuid().ToString("D"));
    inMemory.WriteFile("notes/other.md", Encoding.UTF8.GetBytes("# " + string.Join(" ", Enumerable.Repeat("ordinary", 400)) + "\n"));
    var bounded = Assert.Single(await new CloudMemoryContentsSource(inMemory).RowsAsync(default));
    Assert.InRange(bounded.Name.Length, 1, 256);
  }
}
