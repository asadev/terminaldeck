using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class DevicePresenceWordsTests
{
  private static readonly DateTimeOffset Now = new(2026, 11, 15, 0, 30, 0, TimeSpan.Zero);
  private static CloudDeviceRow Row(DateTimeOffset? seen, string platform = "windows") =>
    new("test-device", "Device", false, null, seen, Platform: platform);
  private static string Words(CloudDeviceRow row, bool connected = false) => DevicePresenceWords.For(row, Now, TimeZoneInfo.Utc, connected);

  [Theory]
  [InlineData("windows")]
  [InlineData("macos")]
  [InlineData("ios")]
  [InlineData("android")]
  [InlineData("web")]
  public void EveryKindUsesTheSamePresenceWords(string platform)
  {
    Assert.Equal("On", Words(Row(Now.AddMinutes(-4), platform)));
    Assert.Equal("Off · last seen 2 hours ago", Words(Row(Now.AddHours(-2), platform)));
    Assert.Equal("Off · last seen 14 Nov 2026", Words(Row(Now.AddDays(-1), platform)));
    Assert.Equal("Off", Words(Row(null, platform)));
  }

  [Theory]
  [InlineData(-1, "On")]
  [InlineData(299999, "On")]
  [InlineData(300000, "Off · last seen 5 minutes ago")]
  [InlineData(3599999, "Off · last seen 59 minutes ago")]
  [InlineData(3600000, "Off · last seen 1 hour ago")]
  [InlineData(5400000, "Off · last seen 1 hour ago")]
  [InlineData(7200000, "Off · last seen 2 hours ago")]
  [InlineData(86399999, "Off · last seen 23 hours ago")]
  [InlineData(86400000, "Off · last seen 14 Nov 2026")]
  public void UsesMacFloorArithmeticAndTheExistingFiveMinuteLimit(long ageMs, string expected) =>
    Assert.Equal(expected, Words(Row(Now.AddMilliseconds(-ageMs))));

  [Fact] public void ConnectedOverridesAnOldOrMissingSighting()
  {
    Assert.Equal("On", Words(Row(Now.AddDays(-30)), connected: true));
    Assert.Equal("On", Words(Row(null), connected: true));
  }

  [Fact] public void NeverSeenIncludesNonPositiveServiceTimestamps()
  {
    Assert.Equal("Off", Words(Row(DateTimeOffset.UnixEpoch)));
    Assert.Equal("Off", Words(Row(DateTimeOffset.UnixEpoch.AddMilliseconds(-1))));
  }

  [Fact] public void DateIncludesTheYearAndUsesTheViewersTimeZone()
  {
    var zone = TimeZoneInfo.CreateCustomTimeZone("Test +04", TimeSpan.FromHours(4), "Test +04", "Test +04");
    Assert.Equal("Off · last seen 14 Nov 2026", DevicePresenceWords.For(Row(Now.AddHours(-25)), Now, zone));
    Assert.Equal("Off · last seen 15 Nov 2025", Words(Row(Now.AddYears(-1))));
  }

  [Fact] public void OwnPcKeepsItsWords() => Assert.Equal("This PC", Words(Row(null) with { ThisDevice = true }));

  [Fact] public void WaitingKeepsItsWordsBeforePresence()
  {
    var trust = new CloudTrustRow("test-device", "Device", CloudTrustStanding.New, "fixture", "fixture", new CloudPublicJwk("EC", "P-256", "fixture", "fixture"), null, false);
    var row = Row(Now) with { Trust = trust };
    Assert.True(trust.CanBeTrusted);
    Assert.Equal("Waiting for you", Words(row, connected: true));
    Assert.Equal("This PC", Words(row with { ThisDevice = true }));
  }
}
