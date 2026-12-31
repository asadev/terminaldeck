using System.Text.Json;
using System.Text.Json.Nodes;
using TerminalDeck.App.Integration;
using TerminalDeck.Core.Mcp;
using TerminalDeck.Core.Tests.Mcp;

namespace TerminalDeck.Core.Tests.Integration;

public sealed class OtherComputersUploadTests
{
  private sealed class FolderScope(Func<bool> allowed) : IMcpCallerScope
  { public bool Has(string kind, string id) => kind == "folders" && allowed(); }

  [Fact]
  public async Task FolderScopeChangedDuringTheLivePermissionWaitIsRechecked()
  {
    var allowed = true; var inside = false; var door = new McpDoor(new FakePermission());
    door.Register("computers.services", async (context, _, ct) =>
    {
      inside = true;
      await OtherComputersService.AuthorizeUploadSourceAsync(context, "C:\\Authorized", ct);
      return JsonSerializer.SerializeToElement(new { authorized = true });
    });
    var caller = door.RegisterCaller(McpTests.Grant("computers.services") with { SessionId = null, Resources = ["settings:devices", "computers:computer"], Scope = new FolderScope(() => allowed) },
      async (_, _, _, _, _) => { if (inside) { await Task.Yield(); allowed = false; } return true; });
    await Assert.ThrowsAsync<McpRefusal>(() => door.CallAsync(caller.Id, "computers.services", JsonSerializer.SerializeToElement(new { computerId = "computer", action = "upload", fields = new { path = "C:\\Authorized\\sample.txt" } })).AsTask());
  }

  private sealed class Source(Action read) : MemoryStream(new byte[60000])
  {
    public int Reads;
    public override ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken ct = default)
    { Reads++; read(); return base.ReadAsync(buffer, ct); }
  }
  [Theory]
  [InlineData(false)]
  [InlineData(true)]
  public async Task ChangedGrantAfterReadyOrReadNeverSendsTheNextBytes(bool duringRead)
  {
    var allowed = true; var data = 0;
    using var source = new Source(() => { if (duringRead) allowed = false; });
    ValueTask Authorize(CancellationToken ct) { ct.ThrowIfCancellationRequested(); if (!allowed) throw new UnauthorizedAccessException("Test grant changed"); return ValueTask.CompletedTask; }
    Task<JsonElement> Request(string type, JsonObject fields, string[] replies, CancellationToken ct)
    {
      if (type == "upload.begin" && !duringRead) allowed = false;
      if (type == "upload.data") { data++; return Task.FromResult(JsonSerializer.SerializeToElement(new { bytes = Convert.FromBase64String(fields["data"]!.GetValue<string>()).Length })); }
      return Task.FromResult(type == "upload.end" ? JsonSerializer.SerializeToElement(new { bytes = source.Length, sha256 = fields["sha256"]!.GetValue<string>() }) : JsonSerializer.SerializeToElement(new { }));
    }
    await Assert.ThrowsAsync<UnauthorizedAccessException>(() => OtherComputersService.TransferSourceAsync(source, "sample.txt", null, Request, Authorize, default));
    Assert.Equal(0, data); Assert.Equal(duringRead ? 1 : 0, source.Reads);
  }

  [Fact]
  public async Task ReplacingThePathDuringReadyCannotReplaceTheOpenedSource()
  {
    var folder = Path.Combine(Path.GetTempPath(), "td-upload-" + Guid.NewGuid().ToString("N")); Directory.CreateDirectory(folder);
    var path = Path.Combine(folder, "source.txt"); await File.WriteAllTextAsync(path, "original bytes");
    try
    {
      await using var source = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, 24576, FileOptions.Asynchronous);
      var sent = new List<byte>();
      Task<JsonElement> Request(string type, JsonObject fields, string[] replies, CancellationToken ct)
      {
        if (type == "upload.begin" && !OperatingSystem.IsWindows()) { File.Move(path, path + ".original"); File.WriteAllText(path, "substitute bytes"); }
        if (type == "upload.data") { var bytes = Convert.FromBase64String(fields["data"]!.GetValue<string>()); sent.AddRange(bytes); return Task.FromResult(JsonSerializer.SerializeToElement(new { bytes = bytes.Length })); }
        return Task.FromResult(type == "upload.end" ? JsonSerializer.SerializeToElement(new { bytes = source.Length, sha256 = fields["sha256"]!.GetValue<string>() }) : JsonSerializer.SerializeToElement(new { }));
      }
      await OtherComputersService.TransferSourceAsync(source, "source.txt", null, Request, _ => ValueTask.CompletedTask, default);
      Assert.Equal("original bytes", System.Text.Encoding.UTF8.GetString(sent.ToArray()));
    }
    finally { Directory.Delete(folder, true); }
  }
}
