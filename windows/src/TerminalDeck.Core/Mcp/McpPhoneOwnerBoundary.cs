using System.Text.Json;
using TerminalDeck.Core.Hoot;
using TerminalDeck.Core.Remote;

namespace TerminalDeck.Core.Mcp;

// A phone's Hoot turn retains its phone authority at the AI tool door. Full
// control lends sessions and folders; it never lends the owner's app identity.
public static class McpPhoneOwnerBoundary
{
  public static void Check(McpGrant grant, string tool, JsonElement arguments, HootState state, Func<string, ApprovedDevice?> current)
  {
    var id = grant.DeviceId ?? (HootPolicy.IsHoot(grant, state) ? HootPhoneAuthority.Device(state) : null);
    if (id is null) return;
    var device = current(id) ?? throw new McpRefusal("The device that requested this action is no longer approved.");
    if (device.IsOwner && device.Access == PhoneAccess.Full) return;
    var owner = tool.StartsWith("accounts.", StringComparison.Ordinal) || tool.StartsWith("settings.", StringComparison.Ordinal) ||
      tool.StartsWith("usage.", StringComparison.Ordinal) || tool.StartsWith("mcp.", StringComparison.Ordinal) || tool.StartsWith("store.", StringComparison.Ordinal) ||
      tool is "remote.status" or "remote.manage" or "remote.workspace" or "sessions.account";
    if (tool is "remote.phone.read" or "remote.phone.manage" && arguments.TryGetProperty("type", out var type) && type.ValueKind == JsonValueKind.String)
      owner |= PhoneOwnerFeatures.RequiresOwner(type.GetString() ?? "");
    if (owner) throw new McpRefusal("Only the owner's own devices may use these settings, logins, usage readings, MCP servers and Store.");
  }
}
