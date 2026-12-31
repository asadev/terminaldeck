using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class W31LbChatWaitTests
{
  [Fact]
  public async Task Unreadable_tick_parts_wait_per_chat_double_and_reset_on_change_or_another_answer()
  {
    using var f = new CloudFolderFixture(); var calls = new List<string>(); var refuse = true;
    CloudChatsSend send = (_, path, bytes) =>
    {
      if (path == "/chats/head") return Task.FromResult(new CloudChatsAnswer(200, Encoding.UTF8.GetBytes("{\"sessions\":[]}")));
      var body = JsonNode.Parse(bytes)!.AsObject();
      var answers = new List<object>();
      foreach (var part in (body["parts"] as JsonArray ?? []).OfType<JsonObject>())
      {
        var id = part["session"]!.GetValue<string>(); calls.Add(id);
        answers.Add(new { session = id, stream = "raw", ok = id != "bad" || !refuse, code = id == "bad" && refuse ? "chat_unreadable" : null });
      }
      return Task.FromResult(new CloudChatsAnswer(200, JsonSerializer.SerializeToUtf8Bytes(new { parts = answers })));
    };
    var bad = Path.Combine(f.Base, "bad.txt"); var good = Path.Combine(f.Base, "good.txt"); File.WriteAllText(bad, "bad"); File.WriteAllText(good, "good");
    var rows = new[] { new CloudChats.Listed(new("bad", "Bad", f.Clock.Ms), new(bad)), new CloudChats.Listed(new("good", "Good", f.Clock.Ms), new(good)) };
    var uploader = new CloudChatsUploader(send, null, () => f.Clock.Ms);
    await uploader.RoundAsync(rows); Assert.Equal(1, calls.Count(c => c == "bad"));
    f.Clock.Advance(30_000); File.AppendAllText(good, " next"); await uploader.RoundAsync(rows);
    Assert.Equal(1, calls.Count(c => c == "bad")); Assert.Equal(2, calls.Count(c => c == "good"));
    f.Clock.Advance(30_000); await uploader.RoundAsync(rows); Assert.Equal(2, calls.Count(c => c == "bad"));
    f.Clock.Advance(60_000); await uploader.RoundAsync(rows); Assert.Equal(2, calls.Count(c => c == "bad"));
    File.AppendAllText(bad, " change"); await uploader.RoundAsync(rows); Assert.Equal(3, calls.Count(c => c == "bad"));
    refuse = false; f.Clock.Advance(60_000); await uploader.RoundAsync(rows); Assert.Equal(4, calls.Count(c => c == "bad"));
    File.AppendAllText(bad, " more"); refuse = true; await uploader.RoundAsync(rows); Assert.Equal(5, calls.Count(c => c == "bad"));
    f.Clock.Advance(60_000); await uploader.RoundAsync(rows); Assert.Equal(6, calls.Count(c => c == "bad"));
  }

  [Theory]
  [InlineData("piece")]
  [InlineData("snap")]
  public async Task An_unreadable_piece_or_saved_chat_does_not_stall_other_chats(string route)
  {
    using var f = new CloudFolderFixture(); var service = new CloudChatsFakeService(); var badCalls = 0;
    var raw = Path.Combine(f.Base, "bad.txt"); File.WriteAllText(raw, route == "snap" ? "{\"events\":[]}" : "tail");
    var good = Path.Combine(f.Base, "good.txt"); File.WriteAllText(good, "good");
    var rows = new[] { new CloudChats.Listed(new("bad", "Bad", f.Clock.Ms), route == "snap" ? new CloudChats.Source(Snap: raw) : new(raw)),
      new CloudChats.Listed(new("good", "Good", f.Clock.Ms), new(good)) };
    CloudChatsSend send = (method, path, bytes) =>
    {
      if (path == "/chats/" + route && JsonNode.Parse(bytes)?["session"]?.GetValue<string>() == "bad")
      { badCalls++; return Task.FromResult(new CloudChatsAnswer(409, Encoding.UTF8.GetBytes("{\"error\":{\"code\":\"chat_unreadable\"}}"))); }
      return service.Send(method, path, bytes);
    };
    var uploader = new CloudChatsUploader(send, Path.Combine(f.Base, "state"), () => f.Clock.Ms);
    await uploader.RoundAsync(rows); f.Clock.Advance(CloudChats.QuietCloseMs + 1); await uploader.RoundAsync(rows);
    Assert.Equal(1, badCalls);
    File.AppendAllText(good, " more"); f.Clock.Advance(30_000); await uploader.RoundAsync(rows);
    Assert.Equal(1, badCalls); Assert.Equal("good more", Encoding.UTF8.GetString(service.BytesOf("good", "raw")));
  }

  [Fact]
  public async Task Unreadable_waits_cap_at_one_day_and_a_new_launch_starts_fresh()
  {
    using var f = new CloudFolderFixture(); var calls = 0;
    CloudChatsSend send = (_, path, bytes) =>
    {
      if (path == "/chats/head") return Task.FromResult(new CloudChatsAnswer(200, Encoding.UTF8.GetBytes("{\"sessions\":[]}")));
      var parts = JsonNode.Parse(bytes)?["parts"] as JsonArray ?? [];
      var answers = parts.OfType<JsonObject>().Select(part => { calls++; return new { session = "bad", stream = "raw", ok = false, code = "chat_unreadable" }; }).ToArray();
      return Task.FromResult(new CloudChatsAnswer(200, JsonSerializer.SerializeToUtf8Bytes(new { parts = answers })));
    };
    var raw = Path.Combine(f.Base, "bad.txt"); File.WriteAllText(raw, "pending");
    var row = new CloudChats.Listed(new("bad", "Bad", f.Clock.Ms), new(raw)); var directory = Path.Combine(f.Base, "state");
    var uploader = new CloudChatsUploader(send, directory, () => f.Clock.Ms); await uploader.RoundAsync([row]);
    long wait = 60_000;
    for (var attempt = 1; attempt <= 13; attempt++)
    {
      f.Clock.Advance(wait - 1); await uploader.RoundAsync([row]); Assert.Equal(attempt, calls);
      f.Clock.Advance(1); await uploader.RoundAsync([row]); Assert.Equal(attempt + 1, calls);
      wait = Math.Min(wait * 2, 86_400_000);
    }
    await new CloudChatsUploader(send, directory, () => f.Clock.Ms).RoundAsync([row]); Assert.Equal(15, calls);
  }

  [Fact]
  public async Task An_unreadable_catch_up_piece_yields_to_the_next_chat_in_the_same_step()
  {
    using var f = new CloudFolderFixture(); var service = new CloudChatsFakeService(); var refused = 0;
    CloudChatsSend send = (method, path, bytes) =>
    {
      if (path == "/chats/piece" && JsonNode.Parse(bytes)?["session"]?.GetValue<string>() == "bad")
      { refused++; return Task.FromResult(new CloudChatsAnswer(409, Encoding.UTF8.GetBytes("{\"error\":{\"code\":\"chat_unreadable\"}}"))); }
      return service.Send(method, path, bytes);
    };
    var bad = Path.Combine(f.Base, "bad.txt"); var good = Path.Combine(f.Base, "good.txt");
    File.WriteAllText(bad, new string('b', CloudChats.RawPieceBytes + 100)); File.WriteAllText(good, new string('g', CloudChats.RawPieceBytes + 100));
    var rows = new[] { new CloudChats.Listed(new("bad", "Bad", f.Clock.Ms + 1), new(bad)), new CloudChats.Listed(new("good", "Good", f.Clock.Ms), new(good)) };
    var uploader = new CloudChatsUploader(send, Path.Combine(f.Base, "state"), () => f.Clock.Ms);
    await uploader.RoundAsync(rows); Assert.True(await uploader.CatchUpStepAsync(rows));
    Assert.Equal(1, refused); Assert.Equal(CloudChats.RawPieceBytes, service.BytesOf("good", "raw").Length);
  }

  [Fact]
  public async Task Another_answer_resets_the_wait_even_when_the_source_bytes_did_not_change()
  {
    using var f = new CloudFolderFixture(); var calls = 0; var code = "chat_unreadable";
    CloudChatsSend send = (_, path, _) =>
    {
      if (path == "/chats/head") return Task.FromResult(new CloudChatsAnswer(200, Encoding.UTF8.GetBytes("{\"sessions\":[]}")));
      calls++;
      return Task.FromResult(new CloudChatsAnswer(200, JsonSerializer.SerializeToUtf8Bytes(new { parts = new[] { new { session = "bad", stream = "raw", ok = false, code } } })));
    };
    var raw = Path.Combine(f.Base, "bad.txt"); File.WriteAllText(raw, "pending"); var row = new CloudChats.Listed(new("bad", "Bad", f.Clock.Ms), new(raw));
    var uploader = new CloudChatsUploader(send, null, () => f.Clock.Ms); await uploader.RoundAsync([row]);
    f.Clock.Advance(60_000); await uploader.RoundAsync([row]); Assert.Equal(2, calls);
    code = "bad_bytes"; f.Clock.Advance(120_000); await uploader.RoundAsync([row]); Assert.Equal(3, calls);
    code = "chat_unreadable"; await uploader.RoundAsync([row]); Assert.Equal(4, calls);
    f.Clock.Advance(60_000); await uploader.RoundAsync([row]); Assert.Equal(5, calls);
  }
}
