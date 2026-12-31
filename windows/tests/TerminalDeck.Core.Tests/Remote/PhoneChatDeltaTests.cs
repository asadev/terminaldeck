using System.Text.Json;
using TerminalDeck.Core.Chats;
using TerminalDeck.Core.Remote;

namespace TerminalDeck.Core.Tests.Remote;

public sealed partial class PhoneHostFeaturesTests
{
  [Fact]
  public async Task LateOwnerAndGuestHaveSeparateCursorsAndWithdrawalDoesNotStopTheOwnersStream()
  {
    await using var engine = new TerminalDeck.Core.Tests.Chats.ChatFixture(); await engine.InitializeAsync();
    using var f = new Fixture(PhoneAccess.Work); f.Host.Engine = engine.Chats;
    const string id = "33333333-3333-3333-3333-333333333333";
    var chat = Chat(id, true, new ChatEvent(1, "message", "answer", "one")); f.Host.Chat.Add(chat); f.Host.Shared.Add(id); await f.Hello();
    await f.Send(new { t = "chats.watch", id });
    var guestFrames = System.Threading.Channels.Channel.CreateUnbounded<JsonElement>();
    var ownerFrames = System.Threading.Channels.Channel.CreateUnbounded<JsonElement>();
    f.App.SetPublisher((channel, bytes, _) => { var frame = Parse(bytes); if (frame.GetProperty("t").GetString() == "chats.events") (channel == "phone" ? guestFrames : ownerFrames).Writer.TryWrite(frame); return ValueTask.CompletedTask; });
    using var stop = new CancellationTokenSource(TimeSpan.FromSeconds(5));
    f.Host.Chat[0] = chat = chat with { Events = [.. chat.Events, new ChatEvent(2, "textDelta", "answer", " two")] }; f.Host.Raise();
    Assert.Single((await guestFrames.Reader.ReadAsync(stop.Token)).GetProperty("events").EnumerateArray());
    f.Trust.AdmitReachChannel("owner", new("owner", "Own phone", "ios", f.Key, false));
    async Task<PhoneApplicationReply> Owner(object value) => await f.App.ReceiveAsync("owner", f.Key, JsonSerializer.SerializeToUtf8Bytes(value), stop.Token);
    await Owner(new { t = "hello", protocol = 1, token = "reach:owner", device = new { name = "Owner", platform = "ios" } });
    var initial = Parse(Assert.Single((await Owner(new { t = "chats.watch", id })).Messages)); Assert.True(initial.GetProperty("reset").GetBoolean());
    f.Host.Chat[0] = chat = chat with { Events = [.. chat.Events, new ChatEvent(3, "textDelta", "answer", " three")] }; f.Host.Raise();
    foreach (var frame in new[] { await guestFrames.Reader.ReadAsync(stop.Token), await ownerFrames.Reader.ReadAsync(stop.Token) })
    {
      Assert.False(frame.GetProperty("reset").GetBoolean());
      Assert.Equal("one two three", Assert.Single(frame.GetProperty("events").EnumerateArray()).GetProperty("value").GetProperty("text").GetString());
    }
    f.Host.Shared.Clear(); f.Host.Chat[0] = chat with { Events = [.. chat.Events, new ChatEvent(4, "textDelta", "answer", " owner only")] }; f.Host.Raise();
    Assert.EndsWith("owner only", Assert.Single((await ownerFrames.Reader.ReadAsync(stop.Token)).GetProperty("events").EnumerateArray()).GetProperty("value").GetProperty("text").GetString());
    Assert.False(guestFrames.Reader.TryRead(out _));
  }
  [Fact]
  public async Task StreamingChatSendsOnlyChangedRowsAndWithdrawnGuestGetsNoMoreText()
  {
    await using var chatEngine = new TerminalDeck.Core.Tests.Chats.ChatFixture(); await chatEngine.InitializeAsync();
    using var f = new Fixture(PhoneAccess.Work); f.Host.Engine = chatEngine.Chats;
    const string id = "33333333-3333-3333-3333-333333333333";
    var events = Enumerable.Range(1, 100).Select(i => new ChatEvent(i, "message", "a" + i, new string('x', 100))).ToArray();
    var chat = Chat(id, true, events); f.Host.Chat.Add(chat); f.Host.Shared.Add(id); await f.Hello();
    var initial = Assert.Single((await f.Send(new { t = "chats.watch", id })).Frames);
    Assert.True(initial.GetProperty("reset").GetBoolean()); Assert.Equal(100, initial.GetProperty("events").GetArrayLength());
    var update = new TaskCompletionSource<JsonElement>(TaskCreationOptions.RunContinuationsAsynchronously);
    f.App.SetPublisher((_, bytes, _) => { var frame = Parse(bytes); if (frame.GetProperty("t").GetString() == "chats.events") update.TrySetResult(frame); return ValueTask.CompletedTask; });
    f.Host.Chat[0] = chat with { Events = [.. events, new ChatEvent(101, "textDelta", "a100", " changed")] }; f.Host.Raise();
    var delta = await update.Task.WaitAsync(TimeSpan.FromSeconds(3));
    Assert.False(delta.GetProperty("reset").GetBoolean());
    var changed = Assert.Single(delta.GetProperty("events").EnumerateArray());
    Assert.Equal("a100", changed.GetProperty("messageId").GetString());
    Assert.EndsWith(" changed", changed.GetProperty("value").GetProperty("text").GetString());
    Assert.True(changed.GetProperty("sequence").GetInt64() > initial.GetProperty("events").EnumerateArray().Max(e => e.GetProperty("sequence").GetInt64()));
    var leaked = false;
    f.App.SetPublisher((_, bytes, _) => { if (Parse(bytes).GetProperty("t").GetString() == "chats.events") leaked = true; return ValueTask.CompletedTask; });
    f.Host.Shared.Clear(); f.Host.Chat[0] = chat with { Events = [.. events, new ChatEvent(102, "textDelta", "a100", " private")] }; f.Host.Raise();
    await Task.Delay(400); Assert.False(leaked);
    using var owner = new Fixture(PhoneAccess.Full, ownAccount: true); owner.Host.Engine = chatEngine.Chats; owner.Host.Chat.Add(f.Host.Chat[0]); await owner.Hello();
    Assert.True(Assert.Single((await owner.Send(new { t = "chats.watch", id })).Frames).GetProperty("reset").GetBoolean());
  }
}
