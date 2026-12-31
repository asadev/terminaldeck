using TerminalDeck.Core.Remote;
namespace TerminalDeck.Core.Tests.Remote;
public sealed class AndroidScreenActivityTests
{
  [Theory]
  [InlineData(true, true, false, true, true)]
  [InlineData(false, true, false, true, false)]
  [InlineData(true, false, false, true, false)]
  [InlineData(true, true, true, true, false)]
  [InlineData(true, true, false, false, false)]
  public void WorkRequiresAVisibleRestoredPage(bool loaded, bool visible, bool minimized, bool page, bool expected)
    => Assert.Equal(expected, AndroidScreenActivity.CanWork(loaded, visible, minimized, page));
}
