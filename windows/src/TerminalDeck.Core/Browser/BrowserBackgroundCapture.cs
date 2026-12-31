using System.Text.Json;

namespace TerminalDeck.Core.Browser;

// A screenshot asks Chromium to paint the current viewport itself. It does not
// depend on a visible compositor frame, a cached preview or an animation frame.
public static class BrowserBackgroundCapture
{
  public static async Task<JsonElement> TakeAsync(Func<string, object, Task<JsonElement>> command, TimeSpan? deadline = null)
  {
    async Task<JsonElement> Step(string method, object args) =>
      await command(method, args).WaitAsync(deadline ?? TimeSpan.FromSeconds(15));
    await Step("Page.setWebLifecycleState", new { state = "active" });
    var metrics = await Step("Page.getLayoutMetrics", new { });
    var viewport = metrics.GetProperty("cssVisualViewport");
    double Number(string name) => viewport.GetProperty(name).GetDouble();
    var x = Number("pageX"); var y = Number("pageY");
    var width = Number("clientWidth"); var height = Number("clientHeight");
    if (!double.IsFinite(x + y + width + height) || x < 0 || y < 0 || width <= 0 || height <= 0 || width > 16384 || height > 16384)
      throw new InvalidOperationException("The page has no usable viewport for a picture.");
    return await Step("Page.captureScreenshot", new {
      format = "png", fromSurface = true, captureBeyondViewport = true,
      clip = new { x, y, width, height, scale = 1 }
    });
  }
}
