using System.Reflection;
using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class W31LaSecretWalkTests
{
  [Fact]
  public void IneligibleNamesDoNoDiskOrLinkWorkAndEligibleLeafLinksTravel()
  {
    var root = Path.Combine(Path.GetTempPath(), "td-eligible-first-" + Guid.NewGuid().ToString("N"));
    Directory.CreateDirectory(root);
    try
    {
      for (var i = 0; i < 100; i++) File.WriteAllText(Path.Combine(root, "ordinary-" + i + ".txt"), "ordinary");
      File.WriteAllText(Path.Combine(root, ".env"), "FIXTURE=one\n");
      File.CreateSymbolicLink(Path.Combine(root, ".env.link"), Path.Combine(root, ".env"));
      var method = typeof(CloudProjectSecretFilesDisk).GetMethod("Walk", BindingFlags.Static | BindingFlags.NonPublic,
        null, [typeof(string), typeof(long), typeof(Action<string>)], null);
      Assert.NotNull(method);
      var inspected = new List<string>();
      var found = (IReadOnlyList<CloudProjectSecretFilesDisk.Walked>)method.Invoke(null,
        [root, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(), (Action<string>)inspected.Add])!;
      Assert.Equal([".env", ".env.link"], found.Select(file => file.Path));
      Assert.All(found, file => Assert.Equal("FIXTURE=one\n", System.Text.Encoding.UTF8.GetString(file.Data)));
      Assert.Equal([".env", ".env.link"], inspected.Order(StringComparer.Ordinal));
    }
    finally { Directory.Delete(root, true); }
  }
}
