using System.Text.Json;
using TerminalDeck.Core.Browser;

namespace TerminalDeck.Core.Tests.Browser;

public sealed class BrowserBackgroundCaptureTests
{
  [Fact]
  public async Task EveryPicturePaintsTheCurrentViewportWithoutShowingOrFocusingAWindow()
  {
    var calls = new List<string>(); var revision = 1;
    Task<JsonElement> Command(string method, object args)
    {
      calls.Add(method);
      if (method == "Page.getLayoutMetrics") return Task.FromResult(JsonSerializer.SerializeToElement(new { cssVisualViewport = new { pageX = 4, pageY = 25, clientWidth = 800, clientHeight = 600 } }));
      if (method == "Page.captureScreenshot") {
        var options = JsonSerializer.SerializeToElement(args);
        Assert.True(options.GetProperty("fromSurface").GetBoolean());
        Assert.True(options.GetProperty("captureBeyondViewport").GetBoolean());
        Assert.Equal(25, options.GetProperty("clip").GetProperty("y").GetInt32());
        return Task.FromResult(JsonSerializer.SerializeToElement(new { data = revision.ToString() }));
      }
      Assert.Equal("Page.setWebLifecycleState", method);
      return Task.FromResult(JsonSerializer.SerializeToElement(new { }));
    }
    Assert.Equal("1", (await BrowserBackgroundCapture.TakeAsync(Command)).GetProperty("data").GetString());
    revision++;
    Assert.Equal("2", (await BrowserBackgroundCapture.TakeAsync(Command)).GetProperty("data").GetString());
    Assert.Equal(6, calls.Count);
  }

  [Fact]
  public async Task ABackgroundPictureHasABoundedWait() =>
    await Assert.ThrowsAsync<TimeoutException>(() => BrowserBackgroundCapture.TakeAsync((_, _) => new TaskCompletionSource<JsonElement>().Task, TimeSpan.FromMilliseconds(20)));
}
