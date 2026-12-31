namespace TerminalDeck.Core.Mcp;

// All shipped app/helper assemblies use the same build version. Read the
// running bytes, rather than a protocol version or an old scaffold constant.
public static class McpAppVersion
{
  public static string Current => typeof(McpAppVersion).Assembly.GetName().Version?.ToString() ?? "unknown";
}
