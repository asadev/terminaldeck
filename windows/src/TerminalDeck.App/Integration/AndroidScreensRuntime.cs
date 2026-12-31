using TerminalDeck.Core.Remote;
using TerminalDeck.Core.Storage;
namespace TerminalDeck.App.Integration;
public sealed partial class AppRuntime
{
  private AndroidScreensController? androidScreens;
  internal bool HasAndroidRecordings => androidScreens?.HasRecordings == true;
  internal Task FinishAndroidRecordingsAsync(CancellationToken ct) => androidScreens?.FinishRecordingsAsync(ct) ?? Task.CompletedTask;
  public AndroidScreensController AndroidScreens
  {
    get {
      if (androidScreens is not null) return androidScreens;
      androidScreens = new(Path.Combine(Root.DirectoryPath, "Pictures"));
      androidScreens.Uses.Changed += () => Changed?.Invoke();
      androidScreens.Changed += () => Changed?.Invoke();
      return androidScreens;
    }
  }
  private JsonStateStore<AndroidScreensPreferences>? androidScreensPreferences;
  public bool ScreensInspector() => (androidScreensPreferences ??= new(Root, "android-screens")).Load()?.Inspector ?? true;
  public void ScreensInspector(bool shown) => (androidScreensPreferences ??= new(Root, "android-screens")).Save(new(shown));
}
