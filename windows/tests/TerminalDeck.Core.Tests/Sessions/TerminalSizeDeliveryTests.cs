using System.Threading.Channels;
using TerminalDeck.Core.Platform;
using TerminalDeck.Core.Sessions;

namespace TerminalDeck.Core.Tests.Sessions;

public sealed class TerminalSizeDeliveryTests
{
  private static readonly TerminalSize Narrow = new(65, 40), Wide = new(147, 40);

  [Fact] public async Task ASizeThatDidNotArriveIsGivenAgainUntilItDoes()
  {
    var way = new Way(); way.Sizes.Ask(Wide);
    foreach (var seconds in new[] { 1, 2, 5, 10, 30, 30 })
    {
      (await way.CallAsync(Wide)).SetException(new TimeoutException());
      (await way.PauseAsync(seconds)).SetResult();
    }
    (await way.CallAsync(Wide)).SetResult();
    await way.NothingMoreAsync();
    // One line, with the size and nothing else of the session.
    Assert.Equal("147x40 not given (TimeoutException), given again in 1 s", Assert.Single(way.Log));
  }
  [Fact] public async Task LookingAtTheSessionGivesAWaitingSizeAtOnce()
  {
    var way = new Way(); way.Sizes.Ask(Wide);
    (await way.CallAsync(Wide)).SetException(new IOException()); await way.PauseAsync(1);
    way.Sizes.Again();
    (await way.CallAsync(Wide)).SetException(new IOException()); await way.PauseAsync(2);
    // Asking for the same size is looking too.
    way.Sizes.Ask(Wide); (await way.CallAsync(Wide)).SetResult();
    way.Sizes.Again(); await way.NothingMoreAsync();
  }
  [Fact] public async Task ANewerSizeTakesThePlaceOfTheOneThatWaits()
  {
    var way = new Way(); way.Sizes.Ask(Narrow);
    (await way.CallAsync(Narrow)).SetException(new IOException()); await way.PauseAsync(1);
    way.Sizes.Ask(Wide); (await way.CallAsync(Wide)).SetResult();
    await way.NothingMoreAsync();
  }
  [Fact] public async Task AnOldSlowSizeNeverLandsAfterANewerOne()
  {
    var way = new Way(); way.Sizes.Ask(Narrow, order: 10); var slow = await way.CallAsync(Narrow);
    way.Sizes.Ask(Wide, order: 12);
    // Sent before the last one, but overtaken on its way here.
    way.Sizes.Ask(Narrow, order: 11);
    await way.NothingMoreAsync(); // The newer one waits for the slow call to end.
    slow.SetException(new IOException()); (await way.CallAsync(Wide)).SetResult();
    await way.NothingMoreAsync(); Assert.Empty(way.Log);
  }
  [Fact] public async Task ANewerSizeCanBeTakenIntoTheCallThatRuns()
  {
    var way = new Way(); way.Sizes.Ask(Narrow); var call = await way.CallAsync(Narrow);
    Assert.Equal(Narrow, way.Sizes.Newest()); way.Sizes.Ask(Wide); Assert.Equal(Wide, way.Sizes.Newest());
    call.SetResult(); await way.NothingMoreAsync();
  }
  [Fact] public async Task TheEndOfTheSessionStopsIt()
  {
    var way = new Way(); way.Sizes.Ask(Wide);
    (await way.CallAsync(Wide)).SetException(new IOException()); var pause = await way.PauseAsync(1);
    way.Sizes.End(); Assert.True(way.Ended.IsCancellationRequested);
    pause.TrySetResult(); way.Sizes.Ask(Narrow); way.Sizes.Again(); await way.NothingMoreAsync();
  }

  // A program whose every call, and every wait between two, ends when the test says so.
  private sealed class Way
  {
    private readonly Channel<(TerminalSize Size, TaskCompletionSource Done)> calls = Channel.CreateUnbounded<(TerminalSize, TaskCompletionSource)>();
    private readonly Channel<(TimeSpan Time, TaskCompletionSource Done)> pauses = Channel.CreateUnbounded<(TimeSpan, TaskCompletionSource)>();
    public readonly List<string> Log = [];
    public CancellationToken Ended;
    public TerminalSizeDelivery Sizes { get; }
    public Way() => Sizes = new((size, ct) =>
    {
      Ended = ct; var done = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
      calls.Writer.TryWrite((size, done)); return new(done.Task);
    }, Log.Add, (time, _) =>
    {
      var done = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
      pauses.Writer.TryWrite((time, done)); return done.Task;
    });
    public async Task<TaskCompletionSource> CallAsync(TerminalSize size)
    {
      var call = await calls.Reader.ReadAsync().AsTask().WaitAsync(TimeSpan.FromSeconds(10)); Assert.Equal(size, call.Size); return call.Done;
    }
    public async Task<TaskCompletionSource> PauseAsync(int seconds)
    {
      var pause = await pauses.Reader.ReadAsync().AsTask().WaitAsync(TimeSpan.FromSeconds(10)); Assert.Equal(seconds, pause.Time.TotalSeconds); return pause.Done;
    }
    public async Task NothingMoreAsync() { await Task.Delay(100); Assert.False(calls.Reader.TryRead(out _)); Assert.False(pauses.Reader.TryRead(out _)); }
  }
}
