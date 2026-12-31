using System.Text.Json;
using TerminalDeck.Core.Mcp;

namespace TerminalDeck.Core.Remote;

public static class AndroidScreensTools
{
  private static readonly string[] Ids = ["devices.list", "devices.open", "devices.shutdown", "devices.screenshot", "devices.button", "devices.tap", "devices.swipe", "devices.type", "devices.tree", "devices.find", "devices.set", "devices.open_app", "devices.record", "devices.recording"];
  public static void Register(McpDoor door, AndroidScreensController screens, Func<McpGrant, string> callerName)
  {
    foreach (var tool in Ids) door.Register(tool, async (context, args, ct) => {
      await context.EnsureCurrentAsync(ct);
      if (tool == "devices.list") {
        if (!McpCallerScopes.CanListAndroidScreens(context.Grant, screens.Devices.Select(d => d.Id)))
          throw new McpRefusal("This caller cannot use Android screens. Ask the owner to allow device access.");
        await screens.RefreshAsync(ct);
        return JsonSerializer.SerializeToElement(new { devices = screens.Devices.Where(d => context.Has("devices", d.Id)).Select(d => new { id = d.Id, name = d.Name, platform = "android", kind = d.Kind, state = d.State, runtime = d.Runtime, available = d.Running, canBoot = d.CanStart, canShutDown = d.CanStop, user = screens.Uses.Current(d.Id, DateTimeOffset.UtcNow) }) });
      }
      if (Text(args, "sessionId") is not null) throw new McpRefusal("Windows uses deviceId on Screens. Omit sessionId; a session phone panel is not supported here.");
      if (screens.Devices.Count == 0) await screens.RefreshAsync(ct);
      var id = Text(args, "deviceId");
      if (id is null && tool is "devices.open_app" or "devices.record" or "devices.recording")
        id = screens.Devices.FirstOrDefault(d => (tool != "devices.open_app" || d.CanStop) && screens.Uses.Current(d.Id, DateTimeOffset.UtcNow)?.Caller == context.Grant.CallerId)?.Id ?? (tool == "devices.open_app" ? screens.Devices.FirstOrDefault(d => d.CanStop && !screens.Uses.UsedByOther(d.Id, context.Grant.CallerId, DateTimeOffset.UtcNow) && context.Has("devices", d.Id))?.Id ?? screens.Devices.FirstOrDefault(d => d.CanStart && context.Has("devices", d.Id))?.Id : null);
      var device = screens.Devices.FirstOrDefault(d => d.Id == id) ?? throw new McpRefusal("Choose an Android device from devices_list.");
      context.Require("devices", device.Id);
      if (tool == "devices.open_app" && (Bool(args, "reset") || Bool(args, "restart") || Bool(args, "uninstall")) && string.IsNullOrWhiteSpace(Text(args, "app")))
        throw new McpRefusal("Name an app to reset, restart or uninstall it.");
      ValidateArguments(tool, args);
      var bridge = screens.Bridge;
      void Used(string action, double? x = null, double? y = null) => screens.Uses.Note(device.Id, context.Grant.CallerId, callerName(context.Grant), action, DateTimeOffset.UtcNow, x, y);
      if (tool == "devices.open") {
        if (device.CanStart) device = await screens.PowerAsync(device, ct);
        else if (!device.Running) throw new McpRefusal(device.Subtitle);
        Used("opened the screen"); return JsonSerializer.SerializeToElement(new { opened = true, deviceId = device.Id });
      }
      if (tool == "devices.shutdown") {
        if (!device.CanStop) throw new McpRefusal("Only a running Android emulator can be shut down.");
        await screens.PowerAsync(device, ct); screens.Uses.Release(context.Grant.CallerId);
        return JsonSerializer.SerializeToElement(new { shutDown = true });
      }
      if (tool == "devices.open_app" && device.CanStart) {
        device = await screens.PowerAsync(device, ct);
      }
      if (!device.Running) throw new McpRefusal(device.Subtitle);
      if (tool == "devices.screenshot") {
        var path = await screens.PictureAsync(device.Id, ct);
        var savedPicture = await File.ReadAllBytesAsync(path, ct);
        Used("took a picture");
        return JsonSerializer.SerializeToElement(new { path, mimeType = "image/png", data = Convert.ToBase64String(savedPicture) });
      }
      if (tool == "devices.recording") return JsonSerializer.SerializeToElement(new { deviceId = device.Id, recording = screens.Recording(device.Id), pendingSave = screens.PendingRecording(device.Id), path = screens.LastRecordingPath(device.Id), error = screens.LastRecordingError(device.Id) });
      if (tool == "devices.record") { if (Text(args, "action") is not ("start" or "stop")) throw new McpRefusal("Choose start or stop for a recording."); var start = Text(args, "action") == "start"; var path = await screens.RecordAsync(device.Id, start, ct); Used(start ? "started recording" : "saved a recording"); return JsonSerializer.SerializeToElement(new { deviceId = device.Id, recording = screens.Recording(device.Id), path }); }
      if (tool == "devices.set") {
        var look = Text(args, "appearance");
        double? size = Text(args, "textSize") switch { "small" => .85, "default" => 1, "large" => 1.15, "extra-large" => 1.3, "largest" => 1.5, _ => null };
        if (look is null && size is null) throw new McpRefusal("Choose appearance or textSize.");
        await bridge.SetAsync(device.Id, look, size, ct); Used("changed settings"); return JsonSerializer.SerializeToElement(await bridge.SettingsAsync(device.Id, ct));
      }
      if (tool == "devices.open_app") {
        if (args.TryGetProperty("arguments", out var extra) && extra.GetArrayLength() > 0) throw new McpRefusal("Windows does not pass Android app extras. Open the app without arguments.");
        if (Bool(args, "apps")) return JsonSerializer.SerializeToElement(await bridge.AppsAsync(device.Id, ct));
        if (Text(args, "installPath") is { } install) context.Require("folders", install);
        await bridge.AppAsync(device.Id, Text(args, "app"), Text(args, "installPath"), Bool(args, "uninstall"), Bool(args, "restart"), Bool(args, "reset"), Text(args, "url"), ct);
        Used(Text(args, "app") == "settings" ? "opened Settings" : "opened an app"); return JsonSerializer.SerializeToElement(new { deviceId = device.Id, opened = true });
      }
      var picture = await bridge.ScreenshotAsync(device.Id, ct);
      var (width, height) = AndroidSdkBridge.PngSize(picture);
      if (tool is "devices.tree" or "devices.find" || tool == "devices.tap" && !args.TryGetProperty("x", out _)) {
        var tree = await Task.Run(() => bridge.Inspect(device.Id, width, height), ct);
        var elements = tree.Elements.Where(e => Matches(e, args)).ToArray();
        if (tool != "devices.tap") return JsonSerializer.SerializeToElement(new { deviceId = device.Id, elements = elements.Take(args.TryGetProperty("limit", out var limit) ? Math.Clamp(limit.GetInt32(), 1, 250) : 100), note = tree.Note });
        if (elements.Length != 1) throw new McpRefusal("Choose one matching element, or give x and y.");
        var taps = NamedTaps(elements[0], args);
        foreach (var namedTap in taps) await bridge.InputAsync(device.Id, namedTap, width, height, ct);
        Used("tapped", taps[0].X, taps[0].Y); return JsonSerializer.SerializeToElement(new { tapped = true });
      }
      ScreenInput input = tool switch {
        "devices.button" when Text(args, "rotate") is { } rotation => new ScreenInput.Rotate(rotation),
        "devices.button" => new ScreenInput.HardwareButton(Text(args, "button") ?? throw new McpRefusal("Choose a button or rotate.")),
        "devices.tap" => new ScreenInput.Tap(Unit(args, "x"), Unit(args, "y"), Math.Clamp(Number(args, "holdMs", 0), 0, 5000)),
        "devices.swipe" => Swipe(args),
        "devices.type" when Text(args, "text") is { } text => new ScreenInput.TypeText(text.Length <= 2000 ? text : throw new McpRefusal("Type up to 2000 characters.")),
        "devices.type" => new ScreenInput.Key(Text(args, "key") ?? throw new McpRefusal("Choose text or a key."), Modifiers(args)),
        _ => throw new McpRefusal("That Android action is unavailable.")
      };
      await bridge.InputAsync(device.Id, input, width, height, ct);
      if (tool == "devices.tap" && Number(args, "count", 1) == 2) await bridge.InputAsync(device.Id, input, width, height, ct);
      if (tool == "devices.type" && Text(args, "text") is not null && Text(args, "key") is { } key) await bridge.InputAsync(device.Id, new ScreenInput.Key(key, Modifiers(args)), width, height, ct);
      Used(tool == "devices.button" ? Text(args, "rotate") is null ? "pressed " + Text(args, "button") : "rotated" : tool == "devices.type" ? "typed" : tool == "devices.swipe" ? "swiped" : "tapped", input is ScreenInput.Tap tap ? tap.X : null, input is ScreenInput.Tap point ? point.Y : null);
      return JsonSerializer.SerializeToElement(new { done = true, deviceId = device.Id });
    });
  }
  // Refuse options the Windows Android transport cannot honour before doing any device work.
  private static void ValidateArguments(string tool, JsonElement args)
  {
    bool Has(string key) => args.TryGetProperty(key, out _);
    if (tool is "devices.find" or "devices.tree" && Has("scope"))
      throw new McpRefusal("Windows cannot choose an Android element scope. Omit scope to read the available labelled and clickable elements.");
    if (tool == "devices.find" && (Has("waitFor") || Has("seconds")))
      throw new McpRefusal("Windows cannot wait for Android elements. Omit waitFor and seconds to find the elements present now.");
    if (tool == "devices.tap") {
      if (Number(args, "count", 1) is not (1 or 2)) throw new McpRefusal("Choose a tap count of 1 or 2.");
      if (Has("x") != Has("y")) throw new McpRefusal("Give both x and y coordinates, or choose an element by name, identifier or role.");
      if (Has("x") && (Has("name") || Has("identifier") || Has("role") || Has("partial"))) throw new McpRefusal("Choose coordinates or an element selector for a tap, in separate calls.");
    }
    if (tool == "devices.button" && Has("button") && Has("rotate")) throw new McpRefusal("Choose a button or a rotation in separate calls.");
    if (tool == "devices.swipe" && Has("direction") && (Has("from") || Has("to"))) throw new McpRefusal("Choose a swipe direction or from and to coordinates, in separate calls.");
    if (tool == "devices.type" && args.TryGetProperty("modifiers", out var modifiers) && modifiers.GetArrayLength() > 0) {
      if (!Has("key")) throw new McpRefusal("Modifiers need a key. Send text and modified keys in separate calls.");
      if (Text(args, "key") == "select-all") throw new McpRefusal("select-all already uses Android's selection shortcut. Omit modifiers.");
    }
    if (tool == "devices.open_app") {
      if (Bool(args, "apps") && (Has("app") || Has("installPath") || Has("url") || Bool(args, "reset") || Bool(args, "restart") || Bool(args, "uninstall")))
        throw new McpRefusal("Keep app listing and app changes in separate calls.");
      if (Text(args, "app") == "settings" && (Bool(args, "reset") || Bool(args, "restart") || Bool(args, "uninstall") || Has("url")))
        throw new McpRefusal("Open Settings on its own. Reset, restart and uninstall require an Android package name; open links in a separate call.");
      if (Bool(args, "uninstall") && !Has("installPath") && (Has("url") || Bool(args, "reset") || Bool(args, "restart")))
        throw new McpRefusal("Keep uninstall and other app actions in separate calls, or name an installPath to reinstall the app first.");
    }
  }
  internal static ScreenInput.Tap[] NamedTaps(ScreenElement element, JsonElement args) => Enumerable.Range(0, (int)Number(args, "count", 1))
    .Select(_ => new ScreenInput.Tap(element.X + element.Width / 2, element.Y + element.Height / 2, Math.Clamp(Number(args, "holdMs", 0), 0, 5000))).ToArray();
  private static string? Text(JsonElement args, string key) => args.TryGetProperty(key, out var value) && value.ValueKind == JsonValueKind.String ? value.GetString() : null;
  private static bool Bool(JsonElement args, string key) => args.TryGetProperty(key, out var value) && value.ValueKind == JsonValueKind.True;
  private static double Number(JsonElement args, string key, double fallback) => args.TryGetProperty(key, out var value) && value.TryGetDouble(out var number) && double.IsFinite(number) ? number : fallback;
  private static double Unit(JsonElement args, string key) { var number = Number(args, key, double.NaN); return double.IsFinite(number) && number is >= 0 and <= 1 ? number : throw new McpRefusal("Use screen positions from 0 to 1."); }
  private static string[] Modifiers(JsonElement args) => args.TryGetProperty("modifiers", out var values) ? values.EnumerateArray().Select(v => v.GetString() ?? "").ToArray() : [];
  private static bool Matches(ScreenElement e, JsonElement args) => (Text(args, "name") is not { } name || (Bool(args, "partial") ? e.Name.Contains(name, StringComparison.OrdinalIgnoreCase) : e.Name.Equals(name, StringComparison.OrdinalIgnoreCase))) && (Text(args, "identifier") is not { } id || e.Identifier == id) && (Text(args, "role") is not { } role || e.Role.Contains(role, StringComparison.OrdinalIgnoreCase));
  private static ScreenInput Swipe(JsonElement args)
  {
    var duration = Math.Clamp(Number(args, "durationMs", 300), 50, 5000);
    if (Text(args, "direction") is { } direction) return direction switch { "up" => new ScreenInput.Swipe(.5, .8, .5, .2, duration), "down" => new ScreenInput.Swipe(.5, .2, .5, .8, duration), "left" => new ScreenInput.Swipe(.8, .5, .2, .5, duration), "right" => new ScreenInput.Swipe(.2, .5, .8, .5, duration), _ => throw new McpRefusal("Choose a swipe direction.") };
    if (!args.TryGetProperty("from", out var from) || !args.TryGetProperty("to", out var to)) throw new McpRefusal("Give from and to, or direction.");
    return new ScreenInput.Swipe(Unit(from, "x"), Unit(from, "y"), Unit(to, "x"), Unit(to, "y"), duration);
  }
}
