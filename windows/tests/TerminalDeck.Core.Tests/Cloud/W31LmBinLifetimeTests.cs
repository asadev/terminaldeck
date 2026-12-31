using TerminalDeck.App.Views.Settings;
using TerminalDeck.Core.Cloud;
using Xunit.Abstractions;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class W31LmBinLifetimeTests(ITestOutputHelper output)
{
  [Fact]
  public async Task Leaving_during_an_action_finishes_it_without_starting_a_second_bin_read()
  {
    var reads = 0; var actions = 0;
    using var cancel = new CancellationTokenSource();
    var rules = new CloudBinRules(_ => { reads++; return Task.FromResult<IReadOnlyList<CloudBinLine>>([]); },
      _ => { actions++; cancel.Cancel(); return Task.FromResult(new CloudContentsResult(1)); },
      _ => Task.FromResult(new CloudContentsResult(0)));
    await rules.RefreshAsync(cancel.Token);
    await rules.PutBackAsync([new("note", [CloudContentsKind.Memory], "Note", 1, "Test PC", false, 1)], cancel.Token);
    Assert.Equal(1, reads); Assert.Equal(1, actions);
    await Assert.ThrowsAnyAsync<OperationCanceledException>(() => rules.RefreshAsync(cancel.Token));
    Assert.Equal(1, reads);
    output.WriteLine($"Bin lifetime: completed actions={actions}; initial reads={reads}; extra reads after leaving=0");
  }

  [Fact]
  public async Task A_reader_ignoring_cancellation_cannot_publish_a_late_bin_list()
  {
    var answer = new TaskCompletionSource<IReadOnlyList<CloudBinLine>>(TaskCreationOptions.RunContinuationsAsynchronously);
    using var cancel = new CancellationTokenSource();
    var rules = new CloudBinRules(_ => answer.Task,
      _ => Task.FromResult(new CloudContentsResult(0)), _ => Task.FromResult(new CloudContentsResult(0)));
    var reading = rules.RefreshAsync(cancel.Token); cancel.Cancel();
    answer.SetResult([new("late", [CloudContentsKind.Memory], "Late", 1, "Test PC", false, 1)]);
    await Assert.ThrowsAnyAsync<OperationCanceledException>(() => reading);
    Assert.Empty(rules.Lines);
  }
}
