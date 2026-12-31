using System.Buffers.Binary;
using System.Text.Json;
using TerminalDeck.Core.Mcp;
using TerminalDeck.Core.Sessions;
using TerminalDeck.Platform.Windows;

namespace TerminalDeck.Core.Tests.Mcp;

public sealed class McpVersionTests
{
  [Fact]
  public void KeeperHelloTellsTheRunningAssemblyVersionWithoutChangingItsProtocolOrInstance()
  {
    var instance = Guid.NewGuid();
    var reply = KeeperPipeServer.RunningVersion(new(Hello: new(KeeperWire.Version, "obsolete-scaffold", instance)));
    Assert.Equal(typeof(McpDoor).Assembly.GetName().Version?.ToString(), reply.Hello?.HostVersion);
    Assert.Equal(instance, reply.Hello?.Instance); Assert.Equal(KeeperWire.Version, reply.Hello?.ProtocolVersion);
  }
  [Fact]
  public async Task RelayDoorTellsTheRunningAssemblyVersionAndRefusesAnUnapprovedCaller()
  {
    var door = new McpDoor(new FakePermission());
    var caller = door.RegisterCaller(McpTests.Grant() with { AllowRelay = true }, (_, _, _, _, _) => ValueTask.FromResult(true));
    var denied = door.RegisterCaller(McpTests.Grant(), (_, _, _, _, _) => ValueTask.FromResult(true));
    var bridge = new McpRelayBridge(door);
    byte[] Request(string token)
    {
      var head = JsonSerializer.SerializeToUtf8Bytes(new { v = 1, authorization = "Bearer " + token });
      var body = JsonSerializer.SerializeToUtf8Bytes(new { jsonrpc = "2.0", id = 1, method = "initialize", @params = new { protocolVersion = "2025-06-18" } });
      var packet = new byte[2 + head.Length + body.Length]; BinaryPrimitives.WriteUInt16BigEndian(packet, checked((ushort)head.Length)); head.CopyTo(packet, 2); body.CopyTo(packet, 2 + head.Length); return packet;
    }
    var reply = Assert.Single(await bridge.ReceiveAsync(Request(caller.Token), default)); var length = BinaryPrimitives.ReadUInt16BigEndian(reply.AsSpan(1));
    using var body = JsonDocument.Parse(reply.AsMemory(3 + length));
    Assert.Equal(typeof(McpDoor).Assembly.GetName().Version?.ToString(), body.RootElement.GetProperty("result").GetProperty("serverInfo").GetProperty("version").GetString());
    var refused = Assert.Single(await bridge.ReceiveAsync(Request(denied.Token), default));
    using var refusedHead = JsonDocument.Parse(refused.AsMemory(3, BinaryPrimitives.ReadUInt16BigEndian(refused.AsSpan(1))));
    Assert.Equal(401, refusedHead.RootElement.GetProperty("status").GetInt32());
  }
}
