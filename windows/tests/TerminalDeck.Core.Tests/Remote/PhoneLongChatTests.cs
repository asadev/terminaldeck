using System.Text.Json;
using TerminalDeck.Core.Chats;
using TerminalDeck.Core.Remote;

namespace TerminalDeck.Core.Tests.Remote;

public sealed class PhoneLongChatTests
{
  [Fact]
  public void ContinuedReplyKeepsItsPlaceBeforeTheToolThatFollowedIt()
  {
    var chat = new ChatRecord(1, new("chat", "claude", "C:\\Sample", "Sample", "a", "b", new()), "key",
      [new ChatEvent(1, "user", "user", "Question"), new ChatEvent(2, "textDelta", "reply", "First "), new ChatEvent(3, "toolCall", "tool", "Read"), new ChatEvent(4, "textDelta", "reply", "second")], [], Busy: true);
    using var page = JsonDocument.Parse(PhoneSessionRows.ChatEvents(chat));
    // Both phones sort the wire sequence before drawing the reset snapshot.
    var rows = page.RootElement.GetProperty("events").EnumerateArray().OrderBy(e => e.GetProperty("sequence").GetInt64()).ToArray();
    Assert.Equal(["user", "reply", "tool"], rows.Select(e => e.GetProperty("messageId").GetString()));
    Assert.Equal("First second", rows[1].GetProperty("value").GetProperty("text").GetString());
  }

  [Theory]
  [InlineData("user")]
  [InlineData("message")]
  [InlineData("toolResult")]
  [InlineData("approval")]
  public void EveryCharacterOfOneLongMessageCanBePagedBackInOrder(string kind)
  {
    var text = string.Concat(Enumerable.Repeat("begin\n\"مرحبا😀<>&\\end", 15000));
    var chat = new ChatRecord(1, new("chat", "claude", "C:\\Sample", "Sample", "a", "b", new()), "key",
      [new ChatEvent(1, "user", "earlier", "before"), new ChatEvent(2, kind, "long", text)], [], Busy: true);
    var all = new List<JsonElement>(); int? before = null; var previous = int.MaxValue;
    do
    {
      var bytes = PhoneSessionRows.ChatEvents(chat, before);
      Assert.True(bytes.Length < PhoneWire.MaximumMessageBytes);
      using var page = JsonDocument.Parse(bytes);
      var first = page.RootElement.GetProperty("first").GetInt32();
      Assert.True(first < previous); previous = first;
      all.InsertRange(0, page.RootElement.GetProperty("events").EnumerateArray().Select(e => e.Clone()));
      before = first;
    } while (before > 0);
    var parts = all.Where(e => e.GetProperty("value").TryGetProperty("sourceMessageId", out var source) && source.GetString() == "long").ToArray();
    Assert.Equal(text, string.Concat(parts.Select(e => e.GetProperty("value").GetProperty("text").GetString())));
    var firstKind = kind == "user" ? "user" : kind == "message" ? "message" : kind;
    Assert.Equal(firstKind, parts[0].GetProperty("kind").GetString());
    // Both released phones discard an older-page row if its identity is
    // already present and ignore deltas after a complete message snapshot.
    Assert.All(parts.Skip(1), e => Assert.Equal(kind == "approval" ? "message" : firstKind, e.GetProperty("kind").GetString()));
    if (kind == "approval") Assert.All(parts.Skip(1), e => Assert.False(e.GetProperty("value").TryGetProperty("requestId", out _)));
    if (kind == "toolResult") Assert.Equal(parts.Length, parts.Select(e => e.GetProperty("value").GetProperty("toolId").GetString()).Distinct().Count());
    Assert.Equal(parts.Length, parts.Select(e => e.GetProperty("messageId").GetString()).Distinct().Count());
    Assert.Equal("before", all[0].GetProperty("value").GetProperty("text").GetString());
    Assert.Equal(all.Count, all.Select(e => e.GetProperty("id").GetString()).Distinct().Count());
    Assert.Equal(all.Select(e => e.GetProperty("sequence").GetInt64()).Order(), all.Select(e => e.GetProperty("sequence").GetInt64()));
  }
}
