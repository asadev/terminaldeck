using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;

namespace TerminalDeck.Core.Mcp;

// A stdio process owns one random HTTP session per caller-key epoch. Concurrent
// calls and cancellation notifications use the same session; a second process
// sharing the key has its own. No request number, key or client name is an id.
public sealed class McpHttpBridgeClient
{
  public const string SessionHeader = "Mcp-Session-Id";
  private readonly object gate = new();
  private readonly Dictionary<string, string> sessions = [];
  private string Session(string credential)
  {
    lock (gate)
    {
      if (!sessions.TryGetValue(credential, out var session)) sessions.Add(credential, session = Guid.NewGuid().ToString("N"));
      return session;
    }
  }
  public async Task<HttpResponseMessage> PostAsync(HttpClient http, Uri address, string credential, string body, CancellationToken ct)
  {
    var session = Session(credential);
    using var request = new HttpRequestMessage(HttpMethod.Post, address) { Content = new StringContent(body, Encoding.UTF8, "application/json") };
    request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", credential);
    request.Headers.Add(SessionHeader, session);
    var reply = await http.SendAsync(request, ct).ConfigureAwait(false);
    // An older app has no session header. A new app must echo this connection,
    // never redirect a waiting call to another caller's session.
    if (reply.Headers.TryGetValues(SessionHeader, out var values) && !values.SequenceEqual([session]))
    { reply.Dispose(); throw new HttpRequestException("The app replied for a different MCP connection."); }
    return reply;
  }
}

public sealed class McpHttpConnectionRefusal(int status) : Exception("This MCP connection is not current.")
{
  public int Status { get; } = status;
}

// The HTTP adapter accepts a session only after authenticating its caller.
// Registration happens at initialize; the binding cannot be moved to a new key.
// Absence of a session deliberately retains the existing legacy endpoint path.
public sealed class McpHttpConnections(McpDoor door)
{
  private readonly object gate = new();
  private readonly Dictionary<string, Guid> owners = [];
  public string? Bind(string? session, string authorization, ReadOnlyMemory<byte> body)
  {
    if (session is null) return null;
    if (!Guid.TryParseExact(session, "N", out _)) throw new McpHttpConnectionRefusal(400);
    Guid caller;
    try { caller = door.Authenticate(authorization.StartsWith("Bearer ", StringComparison.Ordinal) ? authorization[7..] : ""); }
    catch (McpRefusal) { throw new McpHttpConnectionRefusal(401); }
    lock (gate)
    {
      if (owners.TryGetValue(session, out var owner))
      {
        if (owner != caller) throw new McpHttpConnectionRefusal(403);
        return session;
      }
      try
      {
        using var parsed = JsonDocument.Parse(body);
        if (parsed.RootElement.ValueKind != JsonValueKind.Object ||
          !parsed.RootElement.TryGetProperty("method", out var method) || method.ValueKind != JsonValueKind.String || method.GetString() != "initialize")
          throw new McpHttpConnectionRefusal(400);
      }
      catch (JsonException) { throw new McpHttpConnectionRefusal(400); }
      owners.Add(session, caller); return session;
    }
  }
}
