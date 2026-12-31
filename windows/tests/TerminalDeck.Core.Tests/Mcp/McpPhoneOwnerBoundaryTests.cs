using System.Text.Json;
using TerminalDeck.Core.Hoot;
using TerminalDeck.Core.Mcp;
using TerminalDeck.Core.Remote;

namespace TerminalDeck.Core.Tests.Mcp;

public sealed class McpPhoneOwnerBoundaryTests
{
  [Fact]
  public void OwnerManagementRequiresFullAccessAsWellAsAuthenticatedOwnerIdentity()
  {
    var grant = McpTests.Grant("accounts.list") with { DeviceId = "reach-owner" };
    var owner = new ApprovedDevice("reach-owner", "Own phone", "ios", PhoneAccess.Look);
    Assert.Throws<McpRefusal>(() => McpPhoneOwnerBoundary.Check(grant, "accounts.list", JsonSerializer.SerializeToElement(new { }), HootState.Empty, _ => owner));
    McpPhoneOwnerBoundary.Check(grant, "accounts.list", JsonSerializer.SerializeToElement(new { }), HootState.Empty, _ => owner with { Access = PhoneAccess.Full });
  }
  [Theory]
  [InlineData("accounts.list", "{}")]
  [InlineData("mcp.list", "{}")]
  [InlineData("usage.read", "{}")]
  [InlineData("store.browse", "{}")]
  [InlineData("remote.status", "{}")]
  [InlineData("sessions.account", "{\"action\":\"plan\",\"sessionId\":\"shared\"}")]
  [InlineData("remote.phone.read", "{\"type\":\"logins.read\"}")]
  [InlineData("remote.phone.manage", "{\"type\":\"logins.signout\",\"accountId\":\"private\"}")]
  public async Task FullGuestCannotBorrowHootsOwnerIdentityAndAnOwnerStillCan(string tool, string json)
  {
    var device = new ApprovedDevice("guest", "Guest", "ios", PhoneAccess.Full);
    HootState State() => HootState.Empty with { ChatId = "chat", Turns = [new("turn", "ask", new("person") { DeviceId = device.Id, Restricted = true }, HootTurnState.Running, DateTimeOffset.UtcNow, "chat")] };
    var door = new McpDoor(new FakePermission());
    door.CallerBoundary = (grant, spec, args) => McpPhoneOwnerBoundary.Check(grant, spec.Id, args, State(), id => id == device.Id ? device : null);
    var count = 0; door.Register(tool, (_, _, _) => { count++; return ValueTask.FromResult(JsonSerializer.SerializeToElement(new { allowed = true })); });
    var caller = door.RegisterCaller(McpTests.Grant(tool) with { SeatId = HootDesk.Seat }, (_, _, _, _, _) => ValueTask.FromResult(true));
    var args = JsonDocument.Parse(json).RootElement.Clone();
    await Assert.ThrowsAsync<McpRefusal>(async () => await door.CallAsync(caller.Id, tool, args)); Assert.Equal(0, count);
    device = new("reach-owner", "Own phone", "ios", PhoneAccess.Full);
    Assert.True((await door.CallAsync(caller.Id, tool, args)).GetProperty("allowed").GetBoolean()); Assert.Equal(1, count);
  }
  [Fact]
  public async Task GuestKeepsLentSessionActionsButARevokedInitiatorCannotContinue()
  {
    ApprovedDevice? device = new("guest", "Guest", "ios", PhoneAccess.Full);
    var state = HootState.Empty with { ChatId = "chat", Turns = [new("turn", "ask", new("person") { DeviceId = "guest", Restricted = true }, HootTurnState.Running, DateTimeOffset.UtcNow, "chat")] };
    var door = new McpDoor(new FakePermission());
    door.CallerBoundary = (grant, tool, args) => McpPhoneOwnerBoundary.Check(grant, tool.Id, args, state, _ => device);
    door.Register("sessions.rename", (c, _, _) => { c.Require("sessions", "shared"); return ValueTask.FromResult(JsonSerializer.SerializeToElement(new { renamed = true })); });
    var caller = door.RegisterCaller(McpTests.Grant("sessions.rename") with { SeatId = HootDesk.Seat, Resources = ["sessions:shared"] }, (_, _, _, _, _) => ValueTask.FromResult(true));
    var args = JsonSerializer.SerializeToElement(new { sessionId = "shared", title = "Shared" });
    Assert.True((await door.CallAsync(caller.Id, "sessions.rename", args)).GetProperty("renamed").GetBoolean());
    device = null; await Assert.ThrowsAsync<McpRefusal>(async () => await door.CallAsync(caller.Id, "sessions.rename", args));
  }
}
