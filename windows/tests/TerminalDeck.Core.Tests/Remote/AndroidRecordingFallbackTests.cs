using System.Text.Json;
using TerminalDeck.Core.Remote;

namespace TerminalDeck.Core.Tests.Remote;

public sealed class AndroidRecordingFallbackTests
{
  private static byte[] Video() => Convert.FromBase64String(JsonDocument.Parse(File.ReadAllText(Path.Combine(AppContext.BaseDirectory, "Fixtures", "recording-original.json"))).RootElement.GetProperty("mp4").GetString()!);
  [Fact]
  public void FailingOptionalRewriterReturnsTheVerifiedOriginalByteForByte()
  {
    var original = Video(); var expected = original.ToArray();
    Assert.True(AndroidRecordingTiming.UsableOriginal(original));
    var result = AndroidRecordingTiming.FinishOrOriginal(original, TimeSpan.FromSeconds(1), (working, _) => {
      working[0] = 255;
      throw new IOException("Synthetic rewrite failure");
    });
    Assert.Same(original, result);
    Assert.Equal(expected, result);
    Assert.Equal(expected, original);
  }
  [Fact]
  public void AnUnsupportedRewriteStillFinishesWithTheUsableOriginal()
  {
    var original = Video();
    var result = AndroidRecordingTiming.FinishOrOriginal(original, TimeSpan.FromSeconds(-1));
    Assert.Equal(original, result);
  }
  [Fact]
  public void TruncatedMediaNeverBecomesASuccessfulFallback()
  {
    var broken = Video()[..^20]; var called = false;
    Assert.Throws<PhoneRefusal>(() => AndroidRecordingTiming.FinishOrOriginal(broken, TimeSpan.FromSeconds(1), (bytes, _) => { called = true; return bytes; }));
    Assert.False(called);
  }
  [Fact]
  public void AFileHeaderAloneIsNotAVerifiedVideo()
  {
    var header = new byte[32]; "ftyp"u8.CopyTo(header.AsSpan(4));
    Assert.False(AndroidRecordingTiming.UsableOriginal(header));
  }
}
