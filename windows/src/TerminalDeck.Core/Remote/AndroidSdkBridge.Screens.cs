using System.Globalization;
using System.Text;
using System.Text.RegularExpressions;

namespace TerminalDeck.Core.Remote;

// The same SDK transport as the phone panel: no shell on the PC, no second inventory.
public sealed partial class AndroidSdkBridge
{
  public static (int Width, int Height) PngSize(byte[] png)
  {
    if (png.Length < 24 || !png.AsSpan(0, 8).SequenceEqual(new byte[] { 137, 80, 78, 71, 13, 10, 26, 10 }) || Encoding.ASCII.GetString(png, 12, 4) != "IHDR") throw new PhoneRefusal("unavailable", "Android did not return a picture.");
    var width = System.Buffers.Binary.BinaryPrimitives.ReadInt32BigEndian(png.AsSpan(16, 4));
    var height = System.Buffers.Binary.BinaryPrimitives.ReadInt32BigEndian(png.AsSpan(20, 4));
    if (width is < 1 or > 8192 || height is < 1 or > 8192 || (long)width * height > 16_000_000) throw new PhoneRefusal("unavailable", "The Android picture size is not supported.");
    return (width, height);
  }
  private async ValueTask<string> TextAsync(string id, string[] args, CancellationToken ct, int seconds = 12) => Encoding.UTF8.GetString(await RunAsync(Adb, For(id, args), 2_000_000, seconds, ct)).Trim();
  public async ValueTask<bool> BootedAsync(string id, CancellationToken ct) => await TextAsync(id, ["shell", "getprop", "sys.boot_completed"], ct) == "1";
  public async ValueTask ShowHomeAsync(string id, CancellationToken ct) =>
    _ = await TextAsync(id, ["shell", "am", "start", "-a", "android.intent.action.MAIN", "-c", "android.intent.category.HOME"], ct);
  public async ValueTask<bool> HomeReadyAsync(string id, CancellationToken ct)
  {
    try {
      if (!await BootedAsync(id, ct)) return false;
      var home = await TextAsync(id, ["shell", "cmd", "package", "resolve-activity", "--brief", "-a", "android.intent.action.MAIN", "-c", "android.intent.category.HOME"], ct);
      var activities = await TextAsync(id, ["shell", "dumpsys", "activity", "activities"], ct);
      if (!HomeIsForeground(home, activities)) return false;
      var picture = await ScreenshotAsync(id, ct);
      _ = PngSize(picture);
      if (picture.Length < 45 || !picture.AsSpan(picture.Length - 12).SequenceEqual(new byte[] { 0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130 })) return false;
      return true;
    }
    catch (PhoneRefusal) when (!ct.IsCancellationRequested) { return false; }
  }
  internal static bool HomeIsForeground(string resolved, string activities)
  {
    static string Canonical(Match match) {
      var package = match.Groups[1].Value; var activity = match.Groups[2].Value;
      return package + "/" + (activity.StartsWith('.') ? package + activity : activity);
    }
    const string component = @"([A-Za-z][A-Za-z0-9_]*(?:\.[A-Za-z0-9_]+)+)/([A-Za-z0-9_.$]+)";
    var homes = Regex.Matches(resolved, @"(?m)^\s*" + component + @"\s*$");
    if (homes.Count != 1) return false;
    var expected = Canonical(homes[0]);
    foreach (var line in activities.Split('\n'))
      if (line.Contains("mResumedActivity:", StringComparison.Ordinal) || line.Contains("topResumedActivity=", StringComparison.Ordinal)) {
        var foreground = Regex.Match(line, component);
        if (foreground.Success && Canonical(foreground) == expected) return true;
      }
    return false;
  }
  public ValueTask<byte[]> ScreenshotAsync(string id, CancellationToken ct) => RunAsync(Adb, For(id, "exec-out", "screencap", "-p"), 32_000_000, 6, ct);
  public async ValueTask InputAsync(string id, ScreenInput input, int width, int height, CancellationToken ct)
  {
    if (input is ScreenInput.Rotate rotation) { await RotateAsync(id, rotation.Orientation, ct); return; }
    if (input is ScreenInput.TypeText text && !text.Text.All(c => c is >= ' ' and <= '~' && c != '%')) { await TypeUnicodeAsync(id, text.Text, ct); return; }
    await RunAsync(Adb, For(id, ["shell", .. InputCommand(input, width, height)]), 64_000, 7, ct);
  }
  public static AndroidScreenSettings ParseSettings(string appearance, string scale)
  {
    var mode = Regex.Match(appearance, @"Night mode: (yes|no|auto)", RegexOptions.IgnoreCase);
    var look = mode.Success ? mode.Groups[1].Value.ToLowerInvariant() switch { "yes" => "dark", "no" => "light", _ => "auto" } : null;
    return new(look, double.TryParse(scale.Trim(), NumberStyles.Float, CultureInfo.InvariantCulture, out var size) && double.IsFinite(size) && size is >= 0.5 and <= 3 ? size : null);
  }
  private async ValueTask<string> OptionalAsync(string id, string[] args, CancellationToken ct)
  { try { return await TextAsync(id, args, ct); } catch (PhoneRefusal) { return ""; } }
  public async ValueTask<AndroidScreenSettings> SettingsAsync(string id, CancellationToken ct) => ParseSettings(
    await OptionalAsync(id, ["shell", "cmd", "uimode", "night"], ct), await OptionalAsync(id, ["shell", "settings", "get", "system", "font_scale"], ct));
  public async ValueTask SetAsync(string id, string? appearance, double? textSize, CancellationToken ct)
  {
    if (appearance is not null) {
      if (appearance is not ("light" or "dark" or "auto")) throw new PhoneRefusal("bad-message", "Choose Light, Dark or Automatic.");
      await TextAsync(id, ["shell", "cmd", "uimode", "night", appearance == "dark" ? "yes" : appearance == "light" ? "no" : "auto"], ct);
    }
    if (textSize is { } size) {
      if (!double.IsFinite(size) || size is < 0.5 or > 3) throw new PhoneRefusal("bad-message", "Choose a text size from 0.5 to 3.");
      await TextAsync(id, ["shell", "settings", "put", "system", "font_scale", size.ToString(CultureInfo.InvariantCulture)], ct);
    }
    var actual = await SettingsAsync(id, ct);
    if (appearance is not null && actual.Appearance != appearance || textSize is { } asked && (actual.TextSize is not { } got || Math.Abs(got - asked) > .01))
      throw new PhoneRefusal("unavailable", "Android did not apply that setting.");
  }
  public async ValueTask<AndroidScreenInfo> InfoAsync(string id, CancellationToken ct) => new(
    await TextAsync(id, ["shell", "getprop", "ro.product.model"], ct),
    await TextAsync(id, ["shell", "getprop", "ro.build.version.release"], ct),
    await TextAsync(id, ["shell", "wm", "size"], ct),
    await TextAsync(id, ["shell", "getprop", "persist.sys.locale"], ct));
  public static bool IsPackage(string value) => Regex.IsMatch(value, @"^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z0-9_]+)+$");
  private static string Package(string value) => IsPackage(value) ? value : throw new PhoneRefusal("bad-message", "Choose an installed Android app.");
  public static IReadOnlyList<AndroidScreenApp> ParseApps(string text) => text.Split('\n').Select(line => Regex.Match(line.Trim(), @"^package:([A-Za-z][A-Za-z0-9_]*(?:\.[A-Za-z0-9_]+)+)(?:\s+versionCode:(\d+))?$"))
    .Where(m => m.Success).Select(m => new AndroidScreenApp(m.Groups[1].Value, m.Groups[2].Success ? m.Groups[2].Value : null)).DistinctBy(a => a.Id).OrderBy(a => a.Id, StringComparer.OrdinalIgnoreCase).ToArray();
  public async ValueTask<IReadOnlyList<AndroidScreenApp>> AppsAsync(string id, CancellationToken ct) => ParseApps(await TextAsync(id, ["shell", "pm", "list", "packages", "-3", "--show-versioncode"], ct));
  public async ValueTask AppAsync(string id, string? app, string? install, bool uninstall, bool restart, bool reset, string? url, CancellationToken ct)
  {
    if (uninstall && app is not null && app != "settings") {
      var removed = await TextAsync(id, ["uninstall", Package(app)], ct);
      if (removed != "Success") throw new PhoneRefusal("unavailable", "Android did not remove the app.");
      if (install is null) return;
    }
    if (install is not null) {
      var path = Path.GetFullPath(install);
      if (!path.EndsWith(".apk", StringComparison.OrdinalIgnoreCase) || !File.Exists(path)) throw new PhoneRefusal("bad-message", "Choose an APK file on this PC.");
      // APK transfer and Android package verification can take minutes. Keep this bounded and caller-cancellable.
      var result = await TextAsync(id, ["install", "-r", path], ct, seconds: 300);
      if (!result.Contains("Success", StringComparison.Ordinal)) throw new PhoneRefusal("unavailable", "Android did not install the app.");
    }
    if (app == "settings") { await TextAsync(id, ["shell", "am", "start", "-a", "android.settings.SETTINGS"], ct); return; }
    if (app is not null) {
      var package = Package(app);
      if (reset) { var result = await TextAsync(id, ["shell", "pm", "clear", package], ct); if (result != "Success") throw new PhoneRefusal("unavailable", "Android did not clear the app's data."); }
      if (restart) await TextAsync(id, ["shell", "am", "force-stop", package], ct);
      var resultOpen = await TextAsync(id, ["shell", "monkey", "-p", package, "-c", "android.intent.category.LAUNCHER", "1"], ct);
      if (!resultOpen.Contains("Events injected: 1", StringComparison.Ordinal)) throw new PhoneRefusal("unavailable", "Android could not open that app.");
    }
    if (url is not null) {
      if (!Uri.TryCreate(url, UriKind.Absolute, out _) || url.Length > 4096) throw new PhoneRefusal("bad-message", "Choose a valid link.");
      var answer = await TextAsync(id, ["shell", "am", "start", "-a", "android.intent.action.VIEW", "-d", Quote(url)], ct);
      if (answer.Contains("Error:", StringComparison.Ordinal)) throw new PhoneRefusal("unavailable", "Android could not open that link.");
    }
  }
}
