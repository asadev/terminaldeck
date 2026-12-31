using System.Diagnostics;
using TerminalDeck.Core.Remote;

namespace TerminalDeck.Core.Tests.Remote;

[Collection("Android tool inventory")]
public sealed class AndroidRecordingHandshakeTests : IDisposable
{
  private readonly string? savedHome = Environment.GetEnvironmentVariable("ANDROID_HOME");
  private readonly string root = Path.Combine(Path.GetTempPath(), "td-record-handshake-" + Guid.NewGuid().ToString("N"));
  private readonly AndroidSdkBridge bridge = new();
  public AndroidRecordingHandshakeTests()
  {
    Directory.CreateDirectory(Path.Combine(root, "platform-tools"));
    var adb = Path.Combine(root, "platform-tools", "adb");
    var fixture = root.Replace("'", "'\\''", StringComparison.Ordinal);
    File.WriteAllText(adb, "#!/bin/sh\nr='" + fixture + "'\ncase \"$3\" in\n shell)\n  case \"$4\" in\n   *'exec screenrecord'*) printf '%s' \"$$\" > \"$r/pid\"; exec sleep 60;;\n   kill) kill -TERM \"$6\";;\n   rm) rm -f \"$r/pid\"; printf removed > \"$r/removed\";;\n   *) if [ -f \"$r/pid\" ]; then kill -TERM \"$(cat \"$r/pid\")\" 2>/dev/null || true; fi; rm -f \"$r/pid\"; printf removed > \"$r/removed\";;\n  esac;;\n exec-out) cat \"$r/pid\";;\nesac\n");
    if (!OperatingSystem.IsWindows()) File.SetUnixFileMode(adb, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
    Environment.SetEnvironmentVariable("ANDROID_HOME", root);
  }
  public void Dispose()
  {
    Environment.SetEnvironmentVariable("ANDROID_HOME", savedHome);
    Directory.Delete(root, true);
  }
  [UnixAndroidTransportFact]
  public async Task Recording_acquires_its_pid_without_waiting_for_stdout_and_cancel_cleans_it()
  {
    var lease = Guid.NewGuid().ToString("N");
    await bridge.StartRecordingAsync("android:test-device", lease, CancellationToken.None);
    var pid = int.Parse(await File.ReadAllTextAsync(Path.Combine(root, "pid")), System.Globalization.CultureInfo.InvariantCulture);
    using var process = Process.GetProcessById(pid);
    Assert.False(process.HasExited);
    await bridge.CancelRecordingAsync("android:test-device", lease);
    await process.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(3));
    Assert.True(process.HasExited);
    Assert.True(File.Exists(Path.Combine(root, "removed")));
    Assert.False(File.Exists(Path.Combine(root, "pid")));
  }
  [Fact]
  public async Task A_cancelled_start_does_not_spawn_a_recording()
  {
    using var stop = new CancellationTokenSource(); stop.Cancel();
    await Assert.ThrowsAnyAsync<OperationCanceledException>(() => bridge.StartRecordingAsync("android:test-device", Guid.NewGuid().ToString("N"), stop.Token).AsTask());
    Assert.False(File.Exists(Path.Combine(root, "pid")));
  }

}
