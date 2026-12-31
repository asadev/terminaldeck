using System.Text.Json;
using System.Text.Json.Nodes;
using TerminalDeck.Core.Accounts;
using TerminalDeck.Core.Chats;
using TerminalDeck.Core.Mcp;
using TerminalDeck.Core.Platform;
using TerminalDeck.Core.Remote;
using TerminalDeck.Core.Sessions;
using TerminalDeck.Core.Storage;

namespace TerminalDeck.Core.Tests.Remote;

public sealed partial class PhoneHostFeaturesTests
{
  [Fact]
  public async Task AWithdrawnAttachDoesNotReleaseReplayOrHoldUpAnotherSessionClose()
  {
    using var guest = new Fixture(PhoneAccess.Work); const string id = "11111111-1111-1111-1111-111111111111";
    guest.Host.Terminal.Add(Session(id, "shell", SessionState.Running)); guest.Host.Shared.Add(id);
    guest.Host.AttachEntered = new(TaskCreationOptions.RunContinuationsAsynchronously);
    guest.Host.FinishAttach = new(TaskCreationOptions.RunContinuationsAsynchronously);
    var hub = new PhoneTransportHub(guest.App);
    async Task<PhoneApplicationReply> Send(string channel, object value) => await hub.ReceiveAsync(channel, guest.Key, JsonSerializer.SerializeToUtf8Bytes(value), default);
    await Send("phone", new { t = "hello", protocol = 1, token = guest.Pair.Credential, device = new { name = "Guest", platform = "ios" } });
    guest.Trust.AdmitReachChannel("owner", new("owner", "Own phone", "ios", guest.Key, false));
    await Send("owner", new { t = "hello", protocol = 1, token = "reach:owner", device = new { name = "Owner", platform = "ios" } });
    guest.Host.Terminal.Add(Session("other", "shell", SessionState.Running));
    var refused = new TaskCompletionSource<JsonElement>(TaskCreationOptions.RunContinuationsAsynchronously);
    guest.App.SetPublisher((_, bytes, _) => { var frame = Parse(bytes); lock (guest.Pushed) guest.Pushed.Add(frame); if (frame.GetProperty("t").GetString() == "error") refused.TrySetResult(frame); return ValueTask.CompletedTask; });
    var attach = Send("phone", new { t = "attach", id });
    await guest.Host.AttachEntered.Task.WaitAsync(TimeSpan.FromSeconds(2));
    guest.Host.Shared.Clear();
    var close = Send("owner", new { t = "close", id = "other" });
    await Task.WhenAny(close, Task.Delay(300)); var closedWhileAttachWaited = close.IsCompletedSuccessfully;
    guest.Host.FinishAttach.SetResult();
    var reply = await attach.WaitAsync(TimeSpan.FromSeconds(2)); await close.WaitAsync(TimeSpan.FromSeconds(2));
    Assert.True(closedWhileAttachWaited, "A delayed guest attach must release the shared transport before another session closes.");
    Assert.Empty(reply.Messages);
    Assert.Equal("unauthorized", (await refused.Task.WaitAsync(TimeSpan.FromSeconds(2))).GetProperty("code").GetString());
    lock (guest.Pushed) Assert.DoesNotContain(guest.Pushed, f => f.GetProperty("t").GetString() == "output");
    // A current grant still opens replay on the very same connection.
    guest.Host.Shared.Add(id); guest.Host.FinishAttach = null;
    var before = guest.Pushed.Count;
    Assert.Empty((await guest.Send(new { t = "attach", id })).Frames);
    await WaitForPublishedAsync(guest, before + 3);
    lock (guest.Pushed) Assert.Contains(guest.Pushed.Skip(before), f => f.GetProperty("t").GetString() == "output");
  }

}
