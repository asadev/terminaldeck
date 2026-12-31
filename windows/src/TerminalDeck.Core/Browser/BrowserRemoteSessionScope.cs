using System.Security.Cryptography;
using System.Text.Json;
using System.Text.Json.Nodes;
using TerminalDeck.Core.Mcp;

namespace TerminalDeck.Core.Browser;

// A paired computer's session is a browser caller, never the owner application.
// Namespace the binding by both identities so equal session names on two
// computers cannot acquire each other's pages, including after reconnecting.
public sealed class BrowserRemoteSessionScope : IMcpCallerScope
{
  private readonly Func<bool> current;
  public string ComputerId { get; }
  public string RemoteSessionId { get; }
  public string SessionId { get; }

  public BrowserRemoteSessionScope(string computerId, string remoteSessionId, Func<bool> current)
  {
    if (string.IsNullOrWhiteSpace(computerId) || string.IsNullOrWhiteSpace(remoteSessionId))
      throw new McpRefusal("Choose a current session on the paired computer.");
    ComputerId = computerId; RemoteSessionId = remoteSessionId; this.current = current;
    SessionId = "remote-browser:" + Convert.ToHexString(SHA256.HashData(JsonSerializer.SerializeToUtf8Bytes(new[] { computerId, remoteSessionId }))).ToLowerInvariant();
  }

  public bool Has(string kind, string id) => current() && (kind switch
  {
    "sessions" or "chats" => id == SessionId,
    "origins" or "profiles" => true,
    _ => false
  });

  public bool IsCurrentSession(McpGrant grant, string sessionId) => current()
    && ReferenceEquals(grant.Scope, this) && grant.CallerId == SessionId
    // Provisioned caller policies carry no DeviceId; the typed scope and its
    // exact namespaced identity already bind this computer and remote session.
    && (grant.DeviceId is null || grant.DeviceId == ComputerId) && grant.SessionId == SessionId && sessionId == SessionId;

  // The wire names its real remote session; only this one claim may be mapped
  // to the local binding. A window id still goes through BrowserTools' scope.
  public JsonElement MapArguments(JsonElement arguments)
  {
    if (arguments.ValueKind != JsonValueKind.Object) throw new McpRefusal("Supply browser arguments as an object.");
    var mapped = JsonNode.Parse(arguments.GetRawText())!.AsObject();
    if (arguments.TryGetProperty("sessionId", out var claimed))
    {
      if (claimed.ValueKind != JsonValueKind.String || claimed.GetString() != RemoteSessionId)
        throw new McpRefusal("A computer's browser call can only use its own session.");
      mapped["sessionId"] = SessionId;
    }
    return JsonSerializer.SerializeToElement(mapped);
  }
}
