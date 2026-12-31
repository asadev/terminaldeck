using System.Text.Json;
using TerminalDeck.Core.Code;
using TerminalDeck.Core.Remote;

namespace TerminalDeck.Core.Tests.Remote;

public sealed class PhoneRepositoryBoundaryTests : IDisposable
{
  private readonly string root = Path.Combine(Path.GetTempPath(), "td-phone-repo-" + Guid.NewGuid().ToString("N"));
  private sealed class Runner(string root) : ICodeProcessRunner
  {
    public readonly List<string> Commands = [];
    public Task<CodeProcessResult> RunAsync(string executable, IReadOnlyList<string> args, string cwd, TimeSpan timeout, CancellationToken ct, string? input = null)
    {
      var command = string.Join(' ', args.Skip(6)); Commands.Add(command);
      return Task.FromResult(new CodeProcessResult(0, args.Contains("--show-toplevel") ? root : "", ""));
    }
  }
  public PhoneRepositoryBoundaryTests() { Directory.CreateDirectory(Path.Combine(root, "lent")); }
  public void Dispose() => Directory.Delete(root, true);
  [Theory]
  [InlineData("git.status")]
  [InlineData("git.diff")]
  public async Task ASubfolderGrantCannotReadItsParentRepositoryButTheOwnerCan(string type)
  {
    var lent = Path.Combine(root, "lent"); var runner = new Runner(root);
    var features = new PhoneWorkspaceFeatures(_ => [lent], git: new GitClient(runner));
    var request = JsonSerializer.SerializeToElement(new { path = lent, file = "private.txt" });
    await Assert.ThrowsAsync<PhoneRefusal>(async () => await features.HandleAsync("guest", new("guest", "Guest", "ios", PhoneAccess.Work), type, request, null, default));
    Assert.DoesNotContain(runner.Commands, c => c.StartsWith("diff -- ") || c.StartsWith("diff --cached -- "));
    Assert.Single(await features.HandleAsync("owner", new("reach-owner", "Own phone", "ios", PhoneAccess.Full), type, request, null, default));
  }
  [Fact]
  public async Task AGrantToTheWholeRepositoryStillReadsChanges()
  {
    var features = new PhoneWorkspaceFeatures(_ => [root], git: new GitClient(new Runner(root)));
    var result = await features.HandleAsync("guest", new("guest", "Guest", "ios", PhoneAccess.Work), "git.status", JsonSerializer.SerializeToElement(new { path = Path.Combine(root, "lent") }), null, default);
    Assert.True(Assert.Single(result)["status"]!["repo"]!.GetValue<bool>());
  }
}
