using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class W31LkCloudConversationTests : IDisposable
{
  private readonly string root = Path.Combine(Path.GetTempPath(), "td-conversation-" + Guid.NewGuid().ToString("N"));
  public void Dispose() { if (Directory.Exists(root)) Directory.Delete(root, true); }

  [Fact]
  public async Task A_readable_saved_conversation_opens_by_its_reference_without_file_content()
  {
    var saved = new CloudSessionsRead.Row("saved-ref", "session", "Kept name", 12, Readable: true, ClosedAt: 20, MachineOn: false);
    var source = new CloudSessionsContentsSource(_ => Task.FromResult<IReadOnlyList<CloudSessionsRead.Row>>([saved]));
    var row = Assert.Single(await source.RowsAsync(default)); Assert.True(row.CanOpen);
    var opened = await source.OpenAsync(row, default); Assert.NotNull(opened);
    Assert.Equal("Kept name", opened.Name); Assert.Equal(12, opened.ChangedAt);
    Assert.Equal("saved-ref", opened.Conversation!.Ref);
    Assert.Null(opened.Text); Assert.Null(opened.Bytes); Assert.Null(opened.MediaType); Assert.Null(row.Bytes);
    source.ReleasePageDetails(); Assert.Null(await source.OpenAsync(row, default));
  }

  [Fact]
  public async Task An_unreadable_conversation_does_not_offer_open_and_path_fallbacks_are_never_titles()
  {
    var source = new CloudSessionsContentsSource(_ => Task.FromResult<IReadOnlyList<CloudSessionsRead.Row>>(
      [new("r", Name: @"C:\history\raw.jsonl", Readable: false)]));
    var row = Assert.Single(await source.RowsAsync(default));
    Assert.Equal("Chat", row.Name); Assert.False(row.CanOpen); Assert.Null(await source.OpenAsync(row, default));
    Assert.Equal("Chat", CloudChatsContents.ConversationName("/history/raw.jsonl"));
    Assert.Equal("Fix foo/bar", CloudChatsContents.ConversationName("Fix foo/bar"));
  }

  [Fact]
  public void Kept_names_and_conversation_writes_win_over_service_labels_and_tab_activity()
  {
    Directory.CreateDirectory(root); var raw = Path.Combine(root, "raw.jsonl"); var tool = Path.Combine(root, "tool.txt");
    File.WriteAllText(raw, "fixture"); File.WriteAllText(tool, "fixture");
    var written = new DateTime(2026, 1, 2, 3, 4, 0, DateTimeKind.Utc);
    File.SetLastWriteTimeUtc(raw, written); File.SetLastWriteTimeUtc(tool, written.AddMinutes(1));
    var own = new CloudChatsSession("session", "claude", "", "His kept name", "idle", 9_000_000_000_000, 1);
    var local = new CloudSessionsRead.Row("r", "session", "Service name", own.LastUsedAt, Mine: true);
    var remote = local with { Ref = "other", Mine = false };
    var expected = new DateTimeOffset(written.AddMinutes(1)).ToUnixTimeMilliseconds();
    var rows = CloudChatsContents.WithLocalMetadata([local, remote], [own], _ => new(Raw: raw, Tools: [tool]));
    Assert.Equal("His kept name", rows[0].Name); Assert.Equal(expected, rows[0].LastUsedAt);
    Assert.Equal(remote, rows[1]);
    Assert.Equal(42, CloudChats.ConversationChangedAt(CloudChats.Source.None, 42));
    Assert.Equal(expected, Assert.Single(CloudChatsContents.Items([rows[0]])).ChangedAt);
  }
}
