using TerminalDeck.Core.Remote;
namespace TerminalDeck.Core.Tests.Remote;
public sealed class AndroidScreenFailureNoticeTests
{
  [Fact] public void ARecurringFrameFailureShowsOnceUntilRecovery()
  {
    var notice = new AndroidScreenFailureNotice();
    Assert.True(notice.Failed("android:first"));
    Assert.False(notice.Failed("android:first")); // including after the user closes the bar
    Assert.True(notice.Failed("android:second"));
    Assert.True(notice.Recovered("android:first"));
    Assert.False(notice.Recovered("android:first"));
    Assert.True(notice.Failed("android:first")); // a new outage is new information
    Assert.False(notice.Failed("android:second"));
  }
}
