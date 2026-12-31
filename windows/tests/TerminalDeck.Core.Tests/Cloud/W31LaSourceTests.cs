using System.Text;
using TerminalDeck.Core.Cloud;
using TerminalDeck.Core.Code;
using TerminalDeck.Core.Servers;
using TerminalDeck.Core.Storage;
using TerminalDeck.Core.Tests.Mcp;
using TerminalDeck.Core.WhatsApp;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class W31LaSourceTests : IDisposable
{
  private readonly string root = Path.Combine(Path.GetTempPath(), "td-source-marks-" + Guid.NewGuid().ToString("N"));
  private sealed class NoCommand : ICodeProcessRunner
  {
    public Task<CodeProcessResult> RunAsync(string executable, IReadOnlyList<string> arguments, string directory, TimeSpan timeout, CancellationToken cancel, string? input = null) =>
      throw new InvalidOperationException("No command belongs in a read.");
  }
  public void Dispose() { if (Directory.Exists(root)) Directory.Delete(root, true); }

  [Fact]
  public async Task McpHasAStableCheapMarkAndAChangedSettingsFileChangesIt()
  {
    Directory.CreateDirectory(root);
    var path = Path.Combine(root, "settings.json");
    File.WriteAllText(path, "{\"mcpServers\":{\"first\":{\"command\":\"example\"}}}");
    var store = new CloudKeysMcpStore(new(() => path, new NoCommand(), root), () => "PC");
    var tracked = Assert.IsAssignableFrom<ICloudSecretsChangeTrackedStore>(store);
    var before = await tracked.ChangeMarkAsync();
    Assert.NotNull(before);
    Assert.Equal(before, await tracked.ChangeMarkAsync());
    File.AppendAllText(path, " ");
    Assert.NotEqual(before, await tracked.ChangeMarkAsync());
  }

  [Fact]
  public async Task SshHasACheapMarkAndChangingItsOwnKeyChangesIt()
  {
    var data = AppDataRoot.Explicit(root);
    var servers = new ServerStore(data, new TestSecretStore());
    var server = await servers.AddAsync(new("Example", "example.invalid", 22, "user", ServerAuthentication.Key, null) { SshAlias = "example" }, ReadOnlyMemory<byte>.Empty, default);
    var own = Path.Combine(root, "own", server.Id);
    Directory.CreateDirectory(own); File.WriteAllText(Path.Combine(own, "identity"), "fixture-one");
    var store = new CloudKeysSshStore(servers, id => Path.Combine(root, "own", id), new(Path.Combine(root, "travelled")), Path.Combine(root, "ids.json"));
    var tracked = Assert.IsAssignableFrom<ICloudSecretsChangeTrackedStore>(store);
    var before = await tracked.ChangeMarkAsync();
    Assert.NotNull(before); Assert.Equal(before, await tracked.ChangeMarkAsync());
    File.AppendAllText(Path.Combine(own, "identity"), "changed");
    Assert.NotEqual(before, await tracked.ChangeMarkAsync());
  }

  [Fact]
  public async Task WhatsAppMarkTracksKeyChangesWithoutReadingEveryKey()
  {
    var keeper = new WhatsAppKeysInMemory(new Dictionary<string, string> { ["wa-first"] = "fixture-one" });
    var store = new WhatsAppKeysStore(keeper);
    var tracked = Assert.IsAssignableFrom<ICloudSecretsChangeTrackedStore>(store);
    var before = await tracked.ChangeMarkAsync();
    Assert.NotNull(before); Assert.Equal(before, await tracked.ChangeMarkAsync());
    await keeper.SetKeyAsync("fixture-two", "wa-first");
    Assert.NotEqual(before, await tracked.ChangeMarkAsync());
    keeper.SetReady(false);
    Assert.NotEqual(before, await tracked.ChangeMarkAsync());
  }

  [Fact]
  public async Task ProjectFileMarkTracksRootSettingsAndKeyGeneration()
  {
    using var f = new CloudProjectSecretFilesFixture();
    var store = f.Mac("PC");
    f.Write("PC", ".env", "FIXTURE=one\n");
    var tracked = Assert.IsAssignableFrom<ICloudSecretsChangeTrackedStore>(store);
    var before = await tracked.ChangeMarkAsync();
    Assert.NotNull(before); Assert.Equal(before, await tracked.ChangeMarkAsync());
    store.SetKeepOnThisPc(true);
    Assert.NotEqual(before, await tracked.ChangeMarkAsync());
    ((object)store as IDisposable)?.Dispose();
  }

  [Fact]
  public async Task TargetedMcpReadReturnsOnlyRequestedRecordsFromOneSettingsRead()
  {
    Directory.CreateDirectory(root);
    var path = Path.Combine(root, "settings.json");
    File.WriteAllText(path, "{\"mcpServers\":{\"first\":{\"command\":\"example\"},\"second\":{\"command\":\"other\"}}}");
    var store = new CloudKeysMcpStore(new(() => path, new NoCommand(), root), () => "PC");
    var reader = Assert.IsAssignableFrom<ICloudSecretsTargetedStore>(store);
    var rows = await reader.ReadAsync(new HashSet<string> { "second" });
    Assert.Equal("second", Assert.Single(rows).RecordId);
    Assert.Empty(await reader.ReadAsync(new HashSet<string>()));
  }

  private sealed class CountingKeys : IWhatsAppKeyKeeping
  {
    public readonly List<string> Reads = [];
    public Task<bool> ReadyAsync() => Task.FromResult(true);
    public Task<IReadOnlyList<string>> IdsAsync() => throw new InvalidOperationException("A targeted read must not list keys.");
    public Task<string?> KeyAsync(string id) { Reads.Add(id); return Task.FromResult<string?>("fixture-one"); }
    public Task SetKeyAsync(string key, string id) => throw new NotSupportedException();
    public Task<bool> InsertIfAbsentAsync(string key, string id) => throw new NotSupportedException();
    public Task<bool> RemoveAsync(string id, string? expecting) => throw new NotSupportedException();
  }

  [Fact]
  public async Task TargetedWhatsAppReadOpensOnlyTheRequestedKeyWithoutAnIndexRead()
  {
    var keeper = new CountingKeys();
    var reader = Assert.IsAssignableFrom<ICloudSecretsTargetedStore>(new WhatsAppKeysStore(keeper));
    var rows = await reader.ReadAsync(new HashSet<string> { "wa-second" });
    Assert.Equal("wa-second", Assert.Single(rows).RecordId);
    Assert.Equal(["wa-second"], keeper.Reads);
  }

  [Fact]
  public async Task SharedWhatsAppNamesAreParsedOnceForAGroupOfTargetedKeys()
  {
    var keeper = new CountingKeys(); var nameReads = 0;
    Func<Task<IReadOnlyDictionary<string, string>>> names = () =>
    {
      nameReads++;
      return Task.FromResult<IReadOnlyDictionary<string, string>>(new Dictionary<string, string> { ["wa-first"] = "First", ["wa-second"] = "Second" });
    };
    var constructor = typeof(WhatsAppKeysStore).GetConstructors().SingleOrDefault(c => c.GetParameters().Length == 5);
    Assert.NotNull(constructor);
    var store = (WhatsAppKeysStore)constructor.Invoke([keeper, null, "whatsapp", names, null]);
    var reader = Assert.IsAssignableFrom<ICloudSecretsTargetedStore>(store);
    var rows = await reader.ReadAsync(new HashSet<string> { "wa-first", "wa-second" });
    Assert.Equal(2, rows.Count); Assert.Equal(1, nameReads);
    Assert.Equal(["wa-first", "wa-second"], keeper.Reads.Order(StringComparer.Ordinal));
  }

  [Fact]
  public async Task TargetedSshReadOnlyOpensTheRequestedServersFolder()
  {
    var data = AppDataRoot.Explicit(root);
    var servers = new ServerStore(data, new TestSecretStore());
    var first = await servers.AddAsync(new("First", "first.invalid", 22, "user", ServerAuthentication.Key) { SshAlias = "first" }, ReadOnlyMemory<byte>.Empty, default);
    var second = await servers.AddAsync(new("Second", "second.invalid", 22, "user", ServerAuthentication.Key) { SshAlias = "second" }, ReadOnlyMemory<byte>.Empty, default);
    foreach (var server in new[] { first, second })
    {
      var own = Path.Combine(root, "own", server.Id); Directory.CreateDirectory(own);
      File.WriteAllText(Path.Combine(own, "identity"), "fixture-key");
    }
    var opened = new List<string>();
    var store = new CloudKeysSshStore(servers, id => { opened.Add(id); return Path.Combine(root, "own", id); },
      new(Path.Combine(root, "travelled")), Path.Combine(root, "ids.json"));
    var reader = Assert.IsAssignableFrom<ICloudSecretsTargetedStore>(store);
    Assert.Equal(second.Id, Assert.Single(await reader.ReadAsync(new HashSet<string> { second.Id })).RecordId);
    Assert.Equal([second.Id], opened);
  }

  [Fact]
  public async Task TargetedProjectReadDoesNotNoticeUnrelatedMissingFiles()
  {
    using var f = new CloudProjectSecretFilesFixture();
    var store = f.Mac("PC");
    f.Write("PC", ".env", "FIXTURE=one\n"); f.Write("PC", ".env.other", "FIXTURE=two\n");
    var rows = await store.CaptureAsync();
    var wanted = rows.Single(r => CloudProjectSecretFileValue.Decode(r).Path == ".env");
    File.Delete(Path.Combine(f.Folder("PC"), ".env.other"));
    var reader = Assert.IsAssignableFrom<ICloudSecretsTargetedStore>(store);
    var actual = Assert.Single(await reader.ReadAsync(new HashSet<string> { wanted.RecordId }));
    Assert.True(wanted.Same(actual));
    Assert.Empty(await store.NotHereAsync());
    ((object)store as IDisposable)?.Dispose();
  }
}
