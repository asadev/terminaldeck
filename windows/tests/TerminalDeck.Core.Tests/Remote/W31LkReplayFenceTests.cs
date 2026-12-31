using System.Collections.Concurrent;
using System.Text.Json;
using TerminalDeck.Core.Remote;
using TerminalDeck.Core.Sessions;

namespace TerminalDeck.Core.Tests.Remote;

public sealed partial class PhoneHostFeaturesTests
{
  private sealed class ObservedStream(byte[] data, TaskCompletionSource read) : MemoryStream(data)
  {
    public override ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken ct = default)
    { read.TrySetResult(); return base.ReadAsync(buffer, ct); }
  }

  [Fact]
  public async Task W31Lk_fast_attach_and_each_reset_finish_before_their_live_output_and_status()
  {
    using var f = new Fixture(PhoneAccess.Work); const string id = "11111111-1111-4111-8111-111111111111";
    var session = Session(id, "shell", SessionState.Running); f.Host.Terminal.Add(session); f.Host.Shared.Add(id);
    var read = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    using var wire = new MemoryStream();
    foreach (var change in new[] { new SessionEvent(8, id, "data", "live-one"), new(9, id, "reset", "replacement"), new(10, id, "data", "live-two") })
      await KeeperWire.WriteAsync(wire, new KeeperResponse(Event: change), response: true, default);
    f.Host.AttachmentFactory = _ => new(new ObservedStream(wire.ToArray(), read), new(7, session, "kept-replay"));
    var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    var completed = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    var frames = new ConcurrentQueue<JsonElement>(); var first = 0;
    f.App.SetPublisher(async (_, bytes, ct) =>
    {
      var frame = Parse(bytes);
      if (frame.GetProperty("t").GetString() == "attached" && Interlocked.Increment(ref first) == 1)
      { entered.TrySetResult(); await release.Task.WaitAsync(ct); }
      frames.Enqueue(frame);
      if (frame.GetProperty("t").GetString() == "output" && frame.GetProperty("data").GetString() == "live-two") completed.TrySetResult();
    });
    await f.Hello();
    try
    {
      Assert.Empty((await f.Send(new { t = "attach", id, cols = 80, rows = 24 })).Frames);
      await entered.Task.WaitAsync(TimeSpan.FromSeconds(3)); Assert.False(read.Task.IsCompleted);
      release.TrySetResult(); await completed.Task.WaitAsync(TimeSpan.FromSeconds(3));
      var all = frames.ToArray();
      Assert.Equal(new[] { "attached", "output", "status" }, all.Take(3).Select(frame => frame.GetProperty("t").GetString()));
      Assert.Equal("kept-replay", all[1].GetProperty("data").GetString());
      var reset = Array.FindIndex(all, 3, frame => frame.GetProperty("t").GetString() == "attached");
      Assert.True(reset >= 3); Assert.Equal("\u001bcreplacement", all[reset + 1].GetProperty("data").GetString());
      Assert.Equal("status", all[reset + 2].GetProperty("t").GetString());
      Assert.Equal("live-two", all[reset + 3].GetProperty("data").GetString());
    }
    finally { release.TrySetResult(); }
  }

  [Fact]
  public async Task W31Lk_a_replaced_attach_cannot_release_replay_from_the_older_snapshot()
  {
    using var f = new Fixture(PhoneAccess.Work); const string id = "11111111-1111-4111-8111-111111111111";
    var session = Session(id, "shell", SessionState.Running); f.Host.Terminal.Add(session); f.Host.Shared.Add(id);
    var copies = 0;
    f.Host.AttachmentFactory = _ => new(new QuietStream(), new(7, session, Interlocked.Increment(ref copies) == 1 ? "old-covered-copy" : "current-copy"));
    var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    var completed = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    var frames = new ConcurrentQueue<JsonElement>(); var first = 0;
    f.App.SetPublisher(async (_, bytes, _) =>
    {
      var frame = Parse(bytes);
      if (frame.GetProperty("t").GetString() == "attached" && Interlocked.Increment(ref first) == 1)
      { entered.TrySetResult(); await release.Task; }
      frames.Enqueue(frame);
      if (frame.GetProperty("t").GetString() == "status") completed.TrySetResult();
    });
    await f.Hello();
    try
    {
      Assert.Empty((await f.Send(new { t = "attach", id })).Frames); await entered.Task.WaitAsync(TimeSpan.FromSeconds(3));
      Assert.Empty((await f.Send(new { t = "attach", id })).Frames); release.TrySetResult();
      await completed.Task.WaitAsync(TimeSpan.FromSeconds(3));
      var output = frames.Where(frame => frame.GetProperty("t").GetString() == "output").ToArray();
      Assert.Equal("current-copy", Assert.Single(output).GetProperty("data").GetString());
    }
    finally { release.TrySetResult(); }
  }
}
