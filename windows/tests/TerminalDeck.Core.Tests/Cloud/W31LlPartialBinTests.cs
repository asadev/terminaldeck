using TerminalDeck.App.Views.Settings;
using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class W31LlPartialBinTests : IDisposable
{
  private readonly string root = Path.Combine(Path.GetTempPath(), "td-partial-bin-" + Guid.NewGuid().ToString("N"));
  public void Dispose() { if (Directory.Exists(root)) Directory.Delete(root, true); }
  private CloudSecretsDeleteOwner Owner(CloudSecretsSyncEngineTests.Store store, bool failSecond = false)
  {
    var owner = new CloudSecretsDeleteOwner(store, Path.Combine(root, store.SourceId), () => true, r => r.RecordId,
      r => failSecond && r.RecordId == "second" ? throw new CloudFailure("unavailable") : store.RemoveAsync(r));
    owner.UseKeys(new(1, new byte[32], new byte[32]));
    return owner;
  }
  private static CloudContents Contents(params CloudSecretsDeleteOwner[] owners)
  {
    var contents = new CloudContents(() => true, () => new(CloudDeleteBy.Person,
      "11111111-1111-4111-8111-111111111111", "PC", null, null, 50, "00000000-0000-4000-8000-000000000001"));
    contents.Register(new CloudPasswordsContentsSource(() => owners));
    return contents;
  }

  [Theory]
  [InlineData(true)]
  [InlineData(false)]
  public async Task A_later_password_owner_failure_keeps_the_first_owners_confirmed_result(bool cloudOnly)
  {
    var first = new CloudSecretsSyncEngineTests.Store("first-store"); first.Values["first"] = "fixture";
    var second = new CloudSecretsSyncEngineTests.Store("second-store"); second.Values["second"] = "fixture";
    using var a = Owner(first); using var b = Owner(second);
    var contents = Contents(a, b); var page = await contents.ReadAsync();
    second.Locked = true;
    var result = cloudOnly ? await contents.RemoveFromCloudAsync(page.Rows) : await contents.RemoveEverywhereAsync(page.Rows);
    var shown = YourCloudRules.ApplyResult(page, result);
    Assert.Equal(1, result.Done); Assert.Contains("Partly", result.Line);
    Assert.Equal(page.Rows[1], shown.Rows.Last());
    if (cloudOnly) Assert.Equal(CloudItemState.OnlyOnThisPc, shown.Rows[0].State);
    else Assert.Single(shown.Rows);
    Assert.True(second.Values.ContainsKey("second"));
  }

  [Fact]
  public async Task A_password_owner_that_removed_one_item_reports_it_when_the_next_item_fails()
  {
    var store = new CloudSecretsSyncEngineTests.Store();
    store.Values["first"] = "fixture"; store.Values["second"] = "fixture";
    using var owner = Owner(store, failSecond: true);
    var contents = Contents(owner); var page = await contents.ReadAsync();
    var result = await contents.RemoveEverywhereAsync(page.Rows);
    Assert.Equal(1, result.Done); Assert.Contains("Partly", result.Line);
    var shown = YourCloudRules.ApplyResult(page, result);
    Assert.Equal("second", Assert.Single(shown.Rows).Name);
    Assert.False(store.Values.ContainsKey("first")); Assert.True(store.Values.ContainsKey("second"));
  }
}
