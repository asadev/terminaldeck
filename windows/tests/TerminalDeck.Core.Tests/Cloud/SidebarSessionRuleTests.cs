using System.Text.Json;
using TerminalDeck.App.Shell;
using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class SidebarSessionRuleTests
{
  [Fact]
  public void OfflineSessionsRequireAReadableCloudConversationAndHootIsNeverARow()
  {
    var machines = new Dictionary<string, CloudSessionsRead.Machine> { ["off"] = new("off", "Laptop", false, true), ["on"] = new("on", "Desktop", true, true) };
    var input = new[] {
      new CloudSessionsRead.Row("missing", "same", Machine: "off", Readable: false, LastUsedAt: 9),
      new CloudSessionsRead.Row("readable", "same", Machine: "off", Readable: true),
      new CloudSessionsRead.Row("unknown", "unknown", Readable: null),
      new CloudSessionsRead.Row("shell", "shell", Machine: "off", Ai: "shell", Readable: true),
      new CloudSessionsRead.Row("online", "live", Machine: "on", Readable: false),
      new CloudSessionsRead.Row("assistant", "backing", Kind: "hoot", Machine: "on", Readable: true),
      new CloudSessionsRead.Row("old-assistant", "hoot-old", Machine: "off", Readable: true)
    };
    Assert.Equal(["readable", "online"], SidebarCloudRows.From(input, machines, []).Select(r => r.Ref));
  }
  [Fact]
  public void LocalAndLiveRowsAlsoExcludeHoot()
  {
    Assert.Equal(["ordinary"], SidebarCloudRows.LocalRows(new[] { "hoot", "hoot-old", "ordinary" }, id => id, _ => true));
    var rows = new[] { new { id = "hoot", kind = "chat" }, new { id = "hoot-worker", kind = "chat" }, new { id = "backing", kind = "hoot" }, new { id = "ordinary", kind = "chat" } }.Select(row => JsonSerializer.SerializeToElement(row)).ToArray();
    Assert.Equal("ordinary", Assert.Single(SidebarCloudRows.FromLive([new("connection", "Desktop", "windows", rows)], [])).SessionId);
  }
}
