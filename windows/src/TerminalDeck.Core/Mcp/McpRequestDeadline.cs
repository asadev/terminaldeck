using System.Text.Json;

namespace TerminalDeck.Core.Mcp;

// Keep the Android install's SDK bound inside both transport bounds. Other calls
// retain their existing limits, including open_app calls that do not install.
public static class McpRequestDeadline
{
  public static int ServerSeconds(JsonElement request) => IsInstall(request) ? 330 : 150;
  public static int ServerSeconds(ReadOnlyMemory<byte> body)
  {
    try { using var request = JsonDocument.Parse(body); return ServerSeconds(request.RootElement); }
    catch (JsonException) { return 150; }
  }
  public static int BridgeSeconds(string body)
  {
    try { using var request = JsonDocument.Parse(body); return IsInstall(request.RootElement) ? 320 : 140; }
    catch (JsonException) { return 140; }
  }
  private static bool IsInstall(JsonElement request) =>
    request.ValueKind == JsonValueKind.Object &&
    request.TryGetProperty("method", out var method) && method.ValueKind == JsonValueKind.String && method.GetString() == "tools/call" &&
    request.TryGetProperty("params", out var parameters) && parameters.ValueKind == JsonValueKind.Object &&
    parameters.TryGetProperty("name", out var name) && name.ValueKind == JsonValueKind.String && name.GetString() is "devices_open_app" or "devices.open_app" &&
    parameters.TryGetProperty("arguments", out var arguments) && arguments.ValueKind == JsonValueKind.Object &&
    arguments.TryGetProperty("installPath", out var path) && path.ValueKind == JsonValueKind.String && !string.IsNullOrWhiteSpace(path.GetString());
}
