using System.Text.Json;
using TerminalDeck.App.Integration;

namespace TerminalDeck.Core.Tests.Integration;

public sealed class OtherComputersIdentityTests
{
  private static ComputerConnection Route(string id, string state = "Online", string[]? caps = null) => new(id, "Studio", "windows", state, null, caps ?? ["sessions"], []);
  private static ComputerServices Content(string[]? sessions = null, string[]? folders = null, bool hoot = false) => new(
    (sessions ?? ["chat-one"]).Select(id => JsonSerializer.SerializeToElement(new { id, title = "Work", provider = "codex", chat = true })).ToArray(),
    JsonSerializer.SerializeToElement(new { granted = hoot }), [], folders ?? ["C:\\Work"]);
  private static readonly byte[] Key = Enumerable.Repeat((byte)1, 32).ToArray();
  private static IReadOnlyList<ComputerConnection> Project(ComputerConnection[] rows, ComputerServices paired, ComputerServices account, string host = "same-host", byte[]? accountKey = null) =>
    OtherComputersIdentity.EachOnce(rows, [new("paired", "same-host", Key), new("reach-account", host, accountKey ?? Key)], id => id == "paired" ? paired : account);

  [Fact]
  public void MatchingSignedIdentityShowsOnlineAccountOnceWithoutRemovingTheSourceRoutes()
  {
    var rows = new[] { Route("paired"), Route("reach-account") };
    var projected = Project(rows, Content(), Content());
    Assert.Equal("reach-account", Assert.Single(projected).Id);
    Assert.Equal(2, rows.Length);
  }

  [Theory]
  [InlineData("Online", "Disconnected", "paired")]
  [InlineData("Disconnected", "Online", "reach-account")]
  public void OnlineRouteWinsOverAnOfflineTwin(string paired, string account, string expected) =>
    Assert.Equal(expected, Assert.Single(Project([Route("paired", paired), Route("reach-account", account)], Content(), Content())).Id);

  [Fact]
  public void FriendlyNamesNeverMergeDifferentSignedHostsOrKeys()
  {
    var rows = new[] { Route("paired"), Route("reach-account") };
    Assert.Equal(2, Project(rows, Content(), Content(), host: "another-host").Count);
    Assert.Equal(2, Project(rows, Content(), Content(), accountKey: Enumerable.Repeat((byte)2, 32).ToArray()).Count);
  }

  [Fact]
  public void AdditionalSessionsRightsFoldersAndHootKeepBothOnlineRoutes()
  {
    var rows = new[] { Route("paired"), Route("reach-account") };
    Assert.Equal(2, Project(rows, Content(["chat-one", "chat-two"]), Content()).Count);
    Assert.Equal(2, Project([Route("paired", caps: ["sessions", "screen"]), rows[1]], Content(), Content()).Count);
    Assert.Equal(2, Project(rows, Content(folders: ["C:\\Work", "C:\\Other"]), Content()).Count);
    Assert.Equal(2, Project(rows, Content(hoot: true), Content()).Count);
  }

  [Fact]
  public void AccountRouteCanRepresentExtraContentWhenItAlsoCoversPairedContent()
  {
    var rows = new[] { Route("paired"), Route("reach-account") };
    Assert.Equal("reach-account", Assert.Single(Project(rows, Content(), Content(["chat-one", "chat-two"]))).Id);
    Assert.Equal("reach-account", Assert.Single(Project(rows, Content(), Content(hoot: true))).Id);
    Assert.Equal(2, Project(rows, Content(["chat-one", "paired-only"]), Content(["chat-one", "account-only"])).Count);
  }

  [Fact]
  public void ProjectionAfterCallerFilteringKeepsItsAuthorizedPairedRoute() =>
    Assert.Equal("paired", Assert.Single(Project([Route("paired")], Content(), Content())).Id);

  [Fact]
  public void ConnectingTwinRemainsVisibleUntilItsRightsAreKnown() =>
    Assert.Equal(2, Project([Route("paired"), Route("reach-account", "Connecting")], Content(), Content()).Count);

  [Fact]
  public void MissingSignedIdentityDoesNotMergeRows() =>
    Assert.Equal(2, OtherComputersIdentity.EachOnce([Route("paired"), Route("reach-account")], [], _ => Content()).Count);
}
