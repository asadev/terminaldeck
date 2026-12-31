using TerminalDeck.Core.Remote;

namespace TerminalDeck.Core.Tests.Remote;

public sealed class AndroidScreenSettingsReadTests
{
  [Theory]
  [InlineData("", "")]
  [InlineData("", "1.15")]
  [InlineData("Night mode: no", "")]
  public async Task EmptyFirstAnswerIsRetriedUntilBothRealValuesArrive(string appearance, string size)
  {
    var read = new AndroidScreenSettingsRead(); var calls = 0;
    ValueTask<AndroidScreenSettings> Phone(CancellationToken _) => ValueTask.FromResult(++calls == 1
      ? AndroidSdkBridge.ParseSettings(appearance, size) : AndroidSdkBridge.ParseSettings("Night mode: yes", "1.3"));
    Assert.True(await read.RefreshAsync(Phone, default));
    Assert.True(read.Pending);
    Assert.Equal(AndroidSdkBridge.ParseSettings(appearance, size), read.Value);
    Assert.True(await read.RefreshAsync(Phone, default));
    Assert.Equal(new AndroidScreenSettings("dark", 1.3), read.Value);
    Assert.False(read.Pending);
    Assert.False(await read.RefreshAsync(Phone, default));
    Assert.Equal(2, calls);
  }

  [Fact] public async Task RepeatedEmptyAnswersStayPendingWithoutInventingDefaults()
  {
    var read = new AndroidScreenSettingsRead(); var calls = 0;
    ValueTask<AndroidScreenSettings> Phone(CancellationToken _) { calls++; return ValueTask.FromResult(AndroidSdkBridge.ParseSettings("", "null")); }
    Assert.True(await read.RefreshAsync(Phone, default));
    Assert.False(await read.RefreshAsync(Phone, default));
    Assert.True(read.Pending); Assert.Equal(2, calls);
    Assert.Equal(new AndroidScreenSettings(null, null), read.Value);
  }

  [Fact] public async Task SlowReadDoesNotOverlapAndCancellationLeavesItRetryable()
  {
    var read = new AndroidScreenSettingsRead(); var answer = new TaskCompletionSource<AndroidScreenSettings>();
    var first = read.RefreshAsync(_ => new(answer.Task), default);
    Assert.False(await read.RefreshAsync(_ => throw new InvalidOperationException("Overlapping read"), default));
    answer.SetResult(new(null, null)); await first;
    using var stop = new CancellationTokenSource(); stop.Cancel();
    await Assert.ThrowsAnyAsync<OperationCanceledException>(() => read.RefreshAsync(ct => { ct.ThrowIfCancellationRequested(); return ValueTask.FromResult(new AndroidScreenSettings("light", 1)); }, stop.Token));
    Assert.True(read.Pending);
    Assert.True(await read.RefreshAsync(_ => ValueTask.FromResult(new AndroidScreenSettings("light", 1)), default));
    Assert.Equal(new AndroidScreenSettings("light", 1), read.Value);
  }
}
