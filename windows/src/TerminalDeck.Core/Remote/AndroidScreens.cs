using System.Text.Json.Nodes;

namespace TerminalDeck.Core.Remote;

public enum AndroidScreenFilter { All, Emulators, Phones }
public sealed record AndroidScreenDevice(string Id, string Name, string Kind, string State, string Runtime = "", string Model = "", string? AvdId = null)
{
  public bool Running => State == "ready";
  public bool CanStart => Kind == "emulator" && State == "shutdown";
  public bool CanStop => Kind == "emulator" && Running;
  public string Subtitle => State switch { "unauthorized" => "Allow USB debugging", "offline" => "Offline", "shutdown" => "Off", "starting" => "Starting", "stopping" => "Shutting down", _ => Kind == "emulator" ? "Emulator" : Model.Length > 0 ? Model : "Android phone" };
}
public static class AndroidScreenRules
{
  public static IReadOnlyList<AndroidScreenDevice> List(IEnumerable<JsonObject> rows, AndroidScreenFilter filter = AndroidScreenFilter.All, string search = "") => rows
    .Where(r => Text(r, "platform") == "android" && (Text(r, "id").StartsWith("android:", StringComparison.Ordinal) || Text(r, "id").StartsWith("avd:", StringComparison.Ordinal)))
    .Select(r => new AndroidScreenDevice(Text(r, "id"), Text(r, "name"), Text(r, "kind"), Text(r, "state"), Text(r, "runtime"), Text(r, "model"), r["avdId"]?.GetValue<string>()))
    .DistinctBy(r => r.Id).Where(r => filter == AndroidScreenFilter.All || (filter == AndroidScreenFilter.Emulators ? r.Kind == "emulator" : r.Kind == "physical"))
    .Where(r => string.Join(" ", r.Name, r.Model, r.Runtime).Contains(search.Trim(), StringComparison.OrdinalIgnoreCase))
    .OrderByDescending(r => r.Running).ThenBy(r => r.Name, StringComparer.OrdinalIgnoreCase).ThenBy(r => r.Id, StringComparer.Ordinal).ToArray();
  private static string Text(JsonObject row, string key) => row[key]?.GetValue<string>() ?? "";
  // Filtering never changes the selected canvas. An AVD acquires an adb serial when it starts.
  public static string? Selected(IReadOnlyList<AndroidScreenDevice> all, string? chosen) =>
    all.FirstOrDefault(r => r.Id == chosen)?.Id ?? all.FirstOrDefault(r => r.AvdId == chosen)?.Id ?? all.FirstOrDefault()?.Id;
  public static (bool List, bool Inspector) Parts(double width, bool inspector) => (width >= 620, inspector && width >= 1050);
  public static IReadOnlyList<string> Watching(IReadOnlyList<AndroidScreenDevice> all, string? selected, bool grid) =>
    all.Where(r => r.Running && (grid || r.Id == selected)).Select(r => r.Id).ToArray();
}
public sealed record AndroidDeviceUse(string Caller, string Name, string Action, DateTimeOffset At, double? X = null, double? Y = null);
public sealed class AndroidScreenUses
{
  private readonly object gate = new();
  private readonly Dictionary<string, AndroidDeviceUse> uses = [];
  public event Action? Changed;
  public void Note(string id, string caller, string name, string action, DateTimeOffset at, double? x = null, double? y = null)
  { lock (gate) uses[id] = new(caller, name, action, at, x, y); Changed?.Invoke(); }
  public AndroidDeviceUse? Current(string id, DateTimeOffset now)
  { lock (gate) return uses.TryGetValue(id, out var use) && now - use.At <= TimeSpan.FromSeconds(60) ? use : null; }
  public void Release(string caller) { lock (gate) foreach (var id in uses.Where(p => p.Value.Caller == caller).Select(p => p.Key).ToArray()) uses.Remove(id); Changed?.Invoke(); }
  public void Reconcile(IEnumerable<string> connected) { var ids = connected.ToHashSet(StringComparer.Ordinal); lock (gate) foreach (var id in uses.Keys.Where(id => !ids.Contains(id)).ToArray()) uses.Remove(id); }
  public bool UsedByOther(string id, string caller, DateTimeOffset now) => Current(id, now) is { } use && use.Caller != caller;
}
public sealed record AndroidScreenSettings(string? Appearance, double? TextSize);
public sealed record AndroidScreenInfo(string? Model, string? System, string? Screen, string? Language);
public sealed record AndroidScreenApp(string Id, string? Version);
public sealed record AndroidScreensPreferences(bool Inspector = true);
