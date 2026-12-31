using System.Text.Json;
using TerminalDeck.Core.Mcp;

namespace TerminalDeck.Core.Tests.Mcp;

public sealed class McpRequestDeadlineTests
{
  [Theory]
  [InlineData("devices_open_app")]
  [InlineData("devices.open_app")]
  public void Only_an_apk_install_gets_longer_transport_bounds(string name)
  {
    var request = JsonSerializer.SerializeToElement(new { method = "tools/call", @params = new { name, arguments = new { installPath = "large.apk" } } });
    Assert.Equal(330, McpRequestDeadline.ServerSeconds(request));
    Assert.Equal(330, McpRequestDeadline.ServerSeconds(JsonSerializer.SerializeToUtf8Bytes(request)));
    Assert.Equal(320, McpRequestDeadline.BridgeSeconds(request.GetRawText()));
  }
  [Theory]
  [InlineData("tools/call", "devices_open_app", "")]
  [InlineData("tools/call", "devices_open_app", "  ")]
  [InlineData("tools/call", "devices_screenshot", "large.apk")]
  [InlineData("tools/list", "devices_open_app", "large.apk")]
  public void Other_requests_keep_the_existing_limits(string method, string name, string installPath)
  {
    var request = JsonSerializer.SerializeToElement(new { method, @params = new { name, arguments = new { installPath } } });
    Assert.Equal(150, McpRequestDeadline.ServerSeconds(request));
    Assert.Equal(150, McpRequestDeadline.ServerSeconds(JsonSerializer.SerializeToUtf8Bytes(request)));
    Assert.Equal(140, McpRequestDeadline.BridgeSeconds(request.GetRawText()));
  }
  [Theory]
  [InlineData("{}")]
  [InlineData("{\"method\":\"tools/call\",\"params\":{\"name\":\"devices_open_app\",\"arguments\":{}}}")]
  [InlineData("{\"method\":\"tools/call\",\"params\":{\"name\":\"devices_open_app\",\"arguments\":{\"installPath\":5}}}")]
  [InlineData("[]")]
  public void Missing_or_unusable_install_arguments_do_not_extend_a_request(string body)
  {
    using var request = JsonDocument.Parse(body);
    Assert.Equal(150, McpRequestDeadline.ServerSeconds(request.RootElement));
    Assert.Equal(140, McpRequestDeadline.BridgeSeconds(body));
  }
  [Fact] public void Broken_json_keeps_the_bridge_bound()
  { Assert.Equal(140, McpRequestDeadline.BridgeSeconds("{")); Assert.Equal(150, McpRequestDeadline.ServerSeconds("{"u8.ToArray())); }
}
