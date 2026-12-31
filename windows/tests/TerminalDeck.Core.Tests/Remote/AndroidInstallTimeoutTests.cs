using System.Diagnostics;
using TerminalDeck.Core.Remote;

namespace TerminalDeck.Core.Tests.Remote;

// This transport fixture is a local executable, not an Android device. Windows uses the PC proof.
public sealed class UnixAndroidTransportFactAttribute : FactAttribute
{
  public UnixAndroidTransportFactAttribute() { if (OperatingSystem.IsWindows()) Skip = "The fake SDK executable uses a Unix shell; run this transport regression on the Mac."; }
}

[Collection("Android tool inventory")]
public sealed class AndroidInstallTimeoutTests : IDisposable
{
  private readonly string? savedHome = Environment.GetEnvironmentVariable("ANDROID_HOME");
  private readonly string root = Path.Combine(Path.GetTempPath(), "td-android-install-test-" + Guid.NewGuid().ToString("N"));
  private readonly string apk;
  private readonly string pidFile;
  public AndroidInstallTimeoutTests()
  {
    apk = Path.Combine(root, "test.apk"); pidFile = Path.Combine(root, "adb.pid");
    Directory.CreateDirectory(Path.Combine(root, "platform-tools"));
    File.WriteAllText(apk, "test fixture, not a real APK");
    Environment.SetEnvironmentVariable("ANDROID_HOME", root);
  }
  private void FakeAdb(int seconds)
  {
    var adb = Path.Combine(root, "platform-tools", "adb");
    File.WriteAllText(adb, "#!/bin/sh\nprintf '%s' \"$$\" > '" + pidFile.Replace("'", "'\\''", StringComparison.Ordinal) + "'\nsleep " + seconds + "\nprintf 'Success\\n'\n");
    if (!OperatingSystem.IsWindows()) File.SetUnixFileMode(adb, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
  }
  public void Dispose()
  {
    Environment.SetEnvironmentVariable("ANDROID_HOME", savedHome);
    Directory.Delete(root, true);
  }
  [UnixAndroidTransportFact]
  public async Task Install_can_finish_after_twelve_seconds()
  {
    FakeAdb(13);
    await new AndroidSdkBridge().AppAsync("android:test-device", null, apk, false, false, false, null, CancellationToken.None);
  }
  [UnixAndroidTransportFact]
  public async Task Cancel_install_stops_the_sdk_process()
  {
    FakeAdb(30);
    using var stop = new CancellationTokenSource(TimeSpan.FromSeconds(1));
    await Assert.ThrowsAnyAsync<OperationCanceledException>(() => new AndroidSdkBridge().AppAsync("android:test-device", null, apk, false, false, false, null, stop.Token).AsTask());
    var pid = int.Parse(await File.ReadAllTextAsync(pidFile), System.Globalization.CultureInfo.InvariantCulture);
    // WaitForExitAsync is a condition, bounded only in case the SDK process was leaked.
    try { using var child = Process.GetProcessById(pid); await child.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(3)); Assert.True(child.HasExited); }
    catch (ArgumentException) { /* Already reaped by RunAsync. */ }
  }
}
