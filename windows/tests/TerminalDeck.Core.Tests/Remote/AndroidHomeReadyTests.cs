using TerminalDeck.Core.Remote;

namespace TerminalDeck.Core.Tests.Remote;

[Collection("Android tool inventory")]
public sealed class AndroidHomeReadyTests : IDisposable
{
  private readonly string? savedHome = Environment.GetEnvironmentVariable("ANDROID_HOME");
  private readonly string root = Path.Combine(Path.GetTempPath(), "td-home-ready-" + Guid.NewGuid().ToString("N"));
  public AndroidHomeReadyTests()
  {
    Directory.CreateDirectory(Path.Combine(root, "platform-tools"));
    Environment.SetEnvironmentVariable("ANDROID_HOME", root);
  }
  public void Dispose() { Environment.SetEnvironmentVariable("ANDROID_HOME", savedHome); Directory.Delete(root, true); }
  private void Sdk(string boot, string activities, bool picture)
  {
    var png = Path.Combine(root, "screen.png");
    File.WriteAllBytes(png, picture ? Convert.FromBase64String("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aLp0AAAAASUVORK5CYII=") : [0, 1, 2]);
    static string Quote(string s) => "'" + s.Replace("'", "'\\''", StringComparison.Ordinal) + "'";
    var adb = Path.Combine(root, "platform-tools", "adb");
    File.WriteAllText(adb, "#!/bin/sh\ncase \"$*\" in\n" +
      "*sys.boot_completed*) printf '%s' " + Quote(boot) + ";;\n" +
      "*resolve-activity*) printf '%s' 'com.example.launcher/.Home';;\n" +
      "*dumpsys*) printf '%s' " + Quote(activities) + ";;\n" +
      "*screencap*) cat " + Quote(png) + ";;\n" +
      "*) exit 1;;\nesac\n");
    if (!OperatingSystem.IsWindows()) File.SetUnixFileMode(adb, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
  }

  [UnixAndroidTransportFact]
  public async Task BootCompletedDoesNotMeanTheHomeScreenHasArrived()
  {
    Sdk("1", "mResumedActivity: ActivityRecord{a u0 com.example.start/.Boot t1}", true);
    Assert.False(await new AndroidSdkBridge().HomeReadyAsync("android:test-device", default));
  }
  [UnixAndroidTransportFact]
  public async Task ResumedLauncherWithoutAPictureIsNotReady()
  {
    Sdk("1", "mResumedActivity: ActivityRecord{a u0 com.example.launcher/.Home t1}", false);
    Assert.False(await new AndroidSdkBridge().HomeReadyAsync("android:test-device", default));
  }
  [UnixAndroidTransportFact]
  public async Task ResumedLauncherWithAPictureIsReady()
  {
    Sdk("1", "mResumedActivity: ActivityRecord{a u0 com.example.launcher/.Home t1}", true);
    Assert.True(await new AndroidSdkBridge().HomeReadyAsync("android:test-device", default));
  }
  [UnixAndroidTransportFact]
  public async Task BootAndCancellationStillGateReadiness()
  {
    Sdk("0", "mResumedActivity: ActivityRecord{a u0 com.example.launcher/.Home t1}", true);
    Assert.False(await new AndroidSdkBridge().HomeReadyAsync("android:test-device", default));
    using var stop = new CancellationTokenSource(); stop.Cancel();
    await Assert.ThrowsAnyAsync<OperationCanceledException>(() => new AndroidSdkBridge().HomeReadyAsync("android:test-device", stop.Token).AsTask());
  }
  [Theory]
  [InlineData("mResumedActivity: ActivityRecord{a u0 com.example.launcher/.Home t1}", true)]
  [InlineData("topResumedActivity=ActivityRecord{a u0 com.example.launcher/com.example.launcher.Home t1}", true)]
  [InlineData("Hist #0: ActivityRecord{a u0 com.example.launcher/.Home t1}", false)]
  [InlineData("mResumedActivity: ActivityRecord{a u0 com.example.launcher/.Settings t1}", false)]
  public void OnlyTheResolvedForegroundHomeCounts(string activities, bool ready) =>
    Assert.Equal(ready, AndroidSdkBridge.HomeIsForeground("priority=0\ncom.example.launcher/.Home\n", activities));
}
