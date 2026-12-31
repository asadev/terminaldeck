using System.Text;
using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

// 7C-3 safety: a Windows PC joins an account where two Macs already keep a project's AI instruction files. Everything
// runs through the real engine, transport and signed packs against the fixture service (CloudFakeService), never the
// live Cloud. The two "Macs" are this same adapter over their own scratch project folders (it follows the Mac's rules);
// every folder, including the "user profile" whose AI homes are guarded, is a scratch folder, never the real profile.
public sealed class CloudBootFilesJoinTests : IDisposable
{
  private const string Subject = CloudFakeService.Subject;
  private const string MacA = "e3c75f30-363e-4323-a592-cf07fe14c4a6", MacB = "8acf76f0-cb57-4f6e-b2fb-cef16fa3697e", Pc = "7f306256-7209-4b63-962b-14a7b01b12ee";
  private const string Project = "p1";
  private readonly string scratch = Path.Combine(Path.GetTempPath(), "td-7c3-" + Guid.NewGuid().ToString("N"));
  public void Dispose() { try { Directory.Delete(scratch, recursive: true); } catch (DirectoryNotFoundException) { } }

  private sealed class Peer
  {
    public required CloudBootFilesAdapter Adapter;
    public required CloudSyncEngine Engine;
    public required CloudMemoryKeptInMemory Kept;
    public required string Folder;
  }
  private readonly CloudFakeService service = new();
  private readonly CloudTestTrust trust = new();
  private readonly Dictionary<string, CloudTestDevice> devices = [];
  private readonly Dictionary<string, (CloudMemorySlot State, CloudMemorySlot Ledger, CloudMemorySlot Adapter)> slots = [];

  private string FolderOf(string id) => Path.Combine(scratch, id, "app");
  private Peer Make(string id, Dictionary<string, string>? folders = null, bool autoAccept = false)
  {
    if (!devices.TryGetValue(id, out var device)) { device = devices[id] = new CloudTestDevice(id, service); trust.Trusted[id] = device.Jwk; }
    if (!slots.TryGetValue(id, out var s)) s = slots[id] = (new CloudMemorySlot(), new CloudMemorySlot(), new CloudMemorySlot());
    var folder = FolderOf(id);
    Directory.CreateDirectory(folder);
    folders ??= new Dictionary<string, string> { [Project] = folder };
    var kept = new CloudMemoryKeptInMemory();
    var adapter = new CloudBootFilesAdapter(s.Adapter, Path.Combine(scratch, id, "state", "retained"), id, () => folders, () => service.Now, kept,
      userProfile: Path.Combine(scratch, "profile"), stateFolder: Path.Combine(scratch, id, "state"), autoAccept: autoAccept);
    var store = new CloudSyncStore(s.State, s.Ledger, Subject);
    var client = new CloudFeedClient(new CloudSyncEndpoint(CloudFakeService.Base, test: true), Subject, device, service, store, () => service.Now,
      new CloudSyncBackoff(store, () => service.Now, _ => 0));
    var engine = new CloudSyncEngine(Subject, id, client, store, trust, device.Sign, [adapter], null, () => service.Now);
    return new Peer { Adapter = adapter, Engine = engine, Kept = kept, Folder = folder };
  }

  /// Writes a file in a peer's project folder with a fixed time (ms before the service clock).
  private void Write(string id, string relative, string text, long ago)
  {
    var path = Path.Combine([FolderOf(id), .. relative.Split('/')]);
    Directory.CreateDirectory(Path.GetDirectoryName(path)!);
    File.WriteAllText(path, text);
    File.SetLastWriteTimeUtc(path, DateTimeOffset.FromUnixTimeMilliseconds(service.Now - ago).UtcDateTime);
  }
  private string? Read(string id, string relative)
  {
    var path = Path.Combine([FolderOf(id), .. relative.Split('/')]);
    return File.Exists(path) ? File.ReadAllText(path) : null;
  }
  /// Every file under a peer's project folder (hidden ones too), relative path → text.
  private SortedDictionary<string, string> Snapshot(string id)
  {
    var root = FolderOf(id);
    return new(Directory.EnumerateFiles(root, "*", SearchOption.AllDirectories)
      .ToDictionary(f => Path.GetRelativePath(root, f).Replace('\\', '/'), f => File.ReadAllText(f), StringComparer.Ordinal), StringComparer.Ordinal);
  }

  private const string Skill = "---\nname: review\ndescription: Reviews a change\n---\nRead the diff, then the tests.\n";

  /// Two Macs with the project's instruction files already in the account and level with each other.
  private async Task<(Peer A, Peer B)> TwoMacs()
  {
    Write(MacA, "CLAUDE.md", "Rules from Mac A.\n", 900_000);
    Write(MacA, "AGENTS.md", "Agents from Mac A.\n", 900_000);
    Write(MacA, ".claude/skills/review/SKILL.md", Skill, 900_000);
    Write(MacA, ".claude/commands/ship.md", "Ship it.\n", 900_000);
    Write(MacB, "GEMINI.md", "Gemini from Mac B.\n", 800_000);
    var a = Make(MacA); var b = Make(MacB);
    await a.Engine.SettledRoundAsync(default);
    await b.Engine.SettledRoundAsync(default);
    await a.Engine.SettledRoundAsync(default);
    Assert.Equal(Snapshot(MacA), Snapshot(MacB));
    Assert.Equal(5, Snapshot(MacA).Count);
    return (a, b);
  }

  [Fact]
  public async Task A_fresh_PC_receives_every_file_sends_nothing_and_changes_nothing_on_the_Macs()
  {
    var (a, b) = await TwoMacs();
    var macFiles = Snapshot(MacA);
    var sent = service.Segments;

    var pc = Make(Pc);
    await pc.Engine.SettledRoundAsync(default);
    await pc.Engine.SettledRoundAsync(default);
    // An empty folder is "nothing yet": the PC sent no record at all, and received every file byte for byte.
    Assert.Equal(sent, service.Segments);
    Assert.Equal(CloudSyncPhase.Level, pc.Engine.State().Phase);
    Assert.Equal(macFiles, Snapshot(Pc));
    Assert.Equal(0, pc.Adapter.WaitingCount);
    Assert.All(pc.Adapter.Lines, l => Assert.Equal("created", l.Kind));
    Assert.Empty(pc.Kept.Kept);

    // The Macs see nothing new.
    await a.Engine.SettledRoundAsync(default); await b.Engine.SettledRoundAsync(default);
    Assert.Equal(macFiles, Snapshot(MacA));
    Assert.Equal(macFiles, Snapshot(MacB));
    Assert.Equal(sent, service.Segments);

    // The PC restarts from its own disk: still nothing to send, nothing lost or written again.
    var again = Make(Pc);
    await again.Engine.SettledRoundAsync(default);
    Assert.Equal(sent, service.Segments);
    Assert.Equal(macFiles, Snapshot(Pc));
  }

  [Fact]
  public async Task A_newer_first_instruction_file_wins_on_every_device_and_the_older_text_is_kept()
  {
    var (a, b) = await TwoMacs();
    var sent = service.Segments;
    // Instruction files compare their actual times, including the first arrival.
    Write(Pc, "CLAUDE.md", "The PC's own rules.\n", 1_000);

    var pc = Make(Pc);
    await pc.Engine.SettledRoundAsync(default);
    await pc.Engine.SettledRoundAsync(default);
    Assert.Equal("The PC's own rules.\n", Read(Pc, "CLAUDE.md"));
    var kept = Assert.Single(pc.Kept.Kept);
    Assert.Equal("Rules from Mac A.\n", Encoding.UTF8.GetString(kept.Bytes));
    var line = Assert.Single(pc.Adapter.Lines, l => l.Kind == "other-version");
    Assert.Equal("CLAUDE.md", line.Path);
    Assert.Equal(Project, line.Place);
    Assert.NotNull(line.Kept);
    Assert.True(service.Segments > sent);

    // The newer first copy reaches both other devices too.
    await a.Engine.SettledRoundAsync(default); await b.Engine.SettledRoundAsync(default); await pc.Engine.SettledRoundAsync(default);
    Assert.Equal(Snapshot(Pc), Snapshot(MacA));
    Assert.Equal(Snapshot(Pc), Snapshot(MacB));
  }

  [Theory]
  [InlineData(false)]
  [InlineData(true)]
  public async Task First_feed_or_late_history_is_retained_and_only_the_newest_text_is_placed(bool late)
  {
    var pc = Make(Pc);
    if (late) pc.Adapter.FeedRead();
    var source = CloudBootFilesFormat.SourceId(CloudBootFilesPlaceKind.Project, Project);
    var store = Guid.NewGuid().ToString("D");
    string? parent = null;
    for (var i = 0; i < 4; i++)
    {
      var version = Guid.NewGuid().ToString("D");
      var ops = CloudBootFilesFormat.Records(store, "file/" + source + "/CLAUDE.md", source, version, parent is null ? [] : [parent],
        Encoding.UTF8.GetBytes("history " + i), MacA, service.Now - 10_000 + i, Project, "primary");
      foreach (var op in ops) await pc.Adapter.ApplyAsync(op, new(MacA, (ulong)i, null, late), default);
      await pc.Adapter.SettleAsync(default);
      Assert.Null(Read(Pc, "CLAUDE.md"));
      parent = version;
    }
    pc.Adapter.FeedRead();
    var capture = await pc.Adapter.CaptureAsync(() => service.Now, default);
    capture.Commit();
    Assert.Equal("history 3", Read(Pc, "CLAUDE.md"));
    Assert.Single(pc.Adapter.Lines, l => l.Kind == "created");
  }

  [Fact]
  public async Task Repeated_newer_independent_instruction_edits_are_never_permanently_stopped()
  {
    var pc = Make(Pc);
    pc.Adapter.FeedRead();
    var source = CloudBootFilesFormat.SourceId(CloudBootFilesPlaceKind.Project, Project);
    for (var i = 0; i < 5; i++)
    {
      var store = Guid.NewGuid().ToString("D");
      var ops = CloudBootFilesFormat.Records(store, "file/" + source + "/CLAUDE.md", source, Guid.NewGuid().ToString("D"), [],
        Encoding.UTF8.GetBytes("edit " + i), MacA, service.Now - 100 + i, Project, "primary");
      foreach (var op in ops) await pc.Adapter.ApplyAsync(op, new(MacA, (ulong)i, null, false), default);
      Assert.Equal("edit " + i, Read(Pc, "CLAUDE.md"));
    }
    Assert.Equal(4, pc.Kept.Kept.Count);
  }

  [Fact]
  public async Task Nothing_is_sent_before_the_whole_feed_was_read_then_a_new_file_goes_up()
  {
    var (a, _) = await TwoMacs();
    Write(Pc, ".claude/commands/from-pc.md", "Made on the PC.\n", 5_000);
    var pc = Make(Pc);
    var early = await pc.Adapter.CaptureAsync(() => service.Now, default);
    Assert.Empty(early.Operations);

    await pc.Engine.SettledRoundAsync(default);
    await a.Engine.SettledRoundAsync(default);
    Assert.Equal("Made on the PC.\n", Read(MacA, ".claude/commands/from-pc.md"));
    Assert.Equal("Rules from Mac A.\n", Read(Pc, "CLAUDE.md"));
  }

  [Fact]
  public async Task The_newer_edit_is_used_on_every_device_and_the_other_text_is_kept()
  {
    var (a, b) = await TwoMacs();
    var pc = Make(Pc);
    await pc.Engine.SettledRoundAsync(default);

    // Both edit CLAUDE.md apart from each other; the PC's edit is the later one.
    service.Now += 60_000;
    Write(MacA, "CLAUDE.md", "Mac A's edit.\n", 30_000);
    Write(Pc, "CLAUDE.md", "The PC's edit.\n", 10_000);
    await a.Engine.SettledRoundAsync(default);
    await pc.Engine.SettledRoundAsync(default);
    await a.Engine.SettledRoundAsync(default);
    await b.Engine.SettledRoundAsync(default);
    Assert.Equal("The PC's edit.\n", Read(Pc, "CLAUDE.md"));
    Assert.Equal("The PC's edit.\n", Read(MacA, "CLAUDE.md"));
    Assert.Equal("The PC's edit.\n", Read(MacB, "CLAUDE.md"));
    Assert.Contains(pc.Kept.Kept, k => Encoding.UTF8.GetString(k.Bytes) == "Mac A's edit.\n");
    Assert.Contains(a.Kept.Kept, k => Encoding.UTF8.GetString(k.Bytes) == "Mac A's edit.\n");

    // Then Mac B's later edit is the newest: it is used on the PC too, and the PC's text is kept.
    service.Now += 60_000;
    Write(MacB, "CLAUDE.md", "Mac B's edit.\n", 1_000);
    await b.Engine.SettledRoundAsync(default);
    await pc.Engine.SettledRoundAsync(default);
    await a.Engine.SettledRoundAsync(default);
    Assert.Equal("Mac B's edit.\n", Read(Pc, "CLAUDE.md"));
    Assert.Equal("Mac B's edit.\n", Read(MacA, "CLAUDE.md"));
    // Everyone level: another round sends nothing.
    var sent = service.Segments;
    await pc.Engine.SettledRoundAsync(default); await a.Engine.SettledRoundAsync(default); await b.Engine.SettledRoundAsync(default);
    Assert.Equal(sent, service.Segments);
  }

  [Fact]
  public async Task A_removal_by_hand_on_the_PC_or_a_Mac_removal_of_another_version_removes_nothing()
  {
    var (a, _) = await TwoMacs();
    var pc = Make(Pc);
    await pc.Engine.SettledRoundAsync(default);
    var sent = service.Segments;

    // Removed on the PC by hand (two looks 3 s apart): never sent; "Not on this PC"; the Macs keep the file.
    File.Delete(Path.Combine(FolderOf(Pc), "AGENTS.md"));
    await pc.Engine.SettledRoundAsync(default);
    service.Now += 4_000;
    await pc.Engine.SettledRoundAsync(default);
    await a.Engine.SettledRoundAsync(default);
    Assert.Equal(sent, service.Segments);
    Assert.Equal("Agents from Mac A.\n", Read(MacA, "AGENTS.md"));
    Assert.Equal(CloudLocalMark.NotOnThisPc, Assert.Single(await pc.Adapter.NotHereAsync()).Mark);

    // A Mac's removal of a version this PC never used (an edit on top wins): the PC's file stays.
    const string key = "file/project/7031/CLAUDE.md";
    string store = Guid.NewGuid().ToString("D"), parent = Guid.NewGuid().ToString("D"), version = Guid.NewGuid().ToString("D");
    var hash = CloudMemoryFormat.Hash(Encoding.UTF8.GetBytes("Rules from Mac A.\n"));
    var marker = CloudJson.Obj(("format", CloudJson.From("td-file-archive-1")), ("inventoryRow", CloudJson.From("I09")), ("key", CloudJson.From(key)),
      ("parents", CloudJson.Arr([CloudJson.From(parent)])), ("resourceHash", CloudJson.From(hash)), ("storeId", CloudJson.From(store)), ("version", CloudJson.From(version)));
    var opId = CloudMemoryFormat.OperationId(version + "\narchive");
    var removal = new CloudOperation(1, opId, MacA, CloudBootFilesFormat.Domain, CloudMemoryFormat.Uuid(store + "\n" + key + "\narchive"), opId,
      [CloudMemoryFormat.OperationId(parent + "\narchive")], "archive", Project, "primary", new CloudSourceReference("files/I09/project/7031", key, null, hash),
      service.Now, marker, CloudOperation.PayloadHashOf(marker));
    await pc.Adapter.ApplyAsync(removal, new CloudImportOrigin(MacA, 999, null, false), default);
    await pc.Adapter.SettleAsync(default);
    Assert.Equal("Rules from Mac A.\n", Read(Pc, "CLAUDE.md"));
    Assert.Empty(await pc.Adapter.BinGroupsAsync());
  }

  [Fact]
  public async Task One_devices_own_MCP_and_sign_in_files_are_never_sent_and_never_written()
  {
    var never = new[] { ".claude/settings.local.json", "CLAUDE.local.md", ".mcp.json", ".claude/skills/x/settings.json", ".claude/skills/x/hooks/pre.md",
      ".claude/skills/x/mcp.json", ".claude/skills/x/auth.json", ".claude/skills/x/.credentials.json", ".claude/skills/x/token.json", ".claude/agents/hooks.json",
      ".claude/skills/x/node_modules/p/readme.md", ".claude/skills/x/server.pem", ".codex/auth.json", ".gemini/oauth_creds.json", "src/CLAUDE.md" };
    foreach (var path in never) Write(Pc, path, "{\"secret\": true}\n", 5_000);
    Write(Pc, ".claude/skills/x/SKILL.md", "An ordinary skill.\n", 5_000);
    var pc = Make(Pc);
    pc.Adapter.FeedRead();
    var capture = await pc.Adapter.CaptureAsync(() => service.Now, default);
    var keys = capture.Operations.Select(o => ((CloudJson.Object)o.Payload)["key"]!.AsString!).ToArray();
    Assert.Equal(new[] { "file/project/7031/.claude/skills/x/SKILL.md" }, keys);

    // A record that names one of them is refused before a byte is kept or written.
    var before = Snapshot(Pc);
    foreach (var path in never.Append("../outside.md").Append(".claude/skills/../../outside.md"))
    {
      var op = CloudBootFilesFormat.Records(Guid.NewGuid().ToString("D"), "file/project/7031/" + path, "project/7031", Guid.NewGuid().ToString("D"), [],
        Encoding.UTF8.GetBytes("planted\n"), MacA, service.Now, Project, "primary")[0];
      var refused = await Assert.ThrowsAsync<CloudFailure>(() => pc.Adapter.ApplyAsync(op, new CloudImportOrigin(MacA, 1, null, false), default));
      Assert.Equal("invalid_request", refused.Code);
    }
    Assert.Equal(before, Snapshot(Pc));
    Assert.Equal(never.Length + 2, pc.Adapter.Lines.Count);
    Assert.All(pc.Adapter.Lines, line => { Assert.Equal("refused", line.Kind); Assert.StartsWith("The instruction-file", line.Why); });
    // Only this PC's own skill is retained (the Bin's copy if an AI removes it); nothing of a refused record.
    Assert.Equal([CloudMemoryFormat.Hash(Encoding.UTF8.GetBytes("An ordinary skill.\n"))], Directory.GetFiles(Path.Combine(scratch, Pc, "state", "retained")).Select(Path.GetFileName));
  }

  [Fact]
  public async Task The_projects_setup_travels_and_a_setup_file_holding_a_secret_stays_on_this_PC_and_is_counted()
  {
    Write(Pc, "CLAUDE.md", "rules\n", 5_000);
    Write(Pc, ".claude/settings.json", "{\"hooks\": {}}\n", 5_000);
    Write(Pc, ".claude/hooks/guard.py", "print('ok')\n", 5_000);
    Write(Pc, ".codex/agents/reviewer.toml", "name = \"reviewer\"\n", 5_000);
    Write(Pc, ".agents/skills/s/SKILL.md", "S\n", 5_000);
    // A guard and a Codex setting holding a sign-in value: never sent as plain text.
    Write(Pc, ".claude/hooks/call.sh", "#!/bin/sh\ncurl -H 'Authorization: Bearer abcdefghijklmnopqrstuv' x\n", 5_000);
    Write(Pc, ".codex/config.toml", "[mcp_servers.x.env]\nAPI_KEY = \"a1b2c3d4e5f6g7h8\"\n", 5_000);
    // An ordinary skill that only talks about tokens still travels (the check is for setup files only).
    Write(Pc, ".claude/skills/t/SKILL.md", "Explain token = abc123 to the person.\n", 5_000);
    // "Automatically, with my account" (the default trust): a setup file that arrives is written with no click.
    var pc = Make(Pc, autoAccept: true);
    var kept = new List<string>();
    pc.Adapter.SetupKeeper = kept.Add;
    pc.Adapter.FeedRead();
    var capture = await pc.Adapter.CaptureAsync(() => service.Now, default);
    var keys = capture.Operations.Select(o => ((CloudJson.Object)o.Payload)["key"]!.AsString!).Order(StringComparer.Ordinal).ToArray();
    Assert.Equal(new[] { ".agents/skills/s/SKILL.md", ".claude/hooks/guard.py", ".claude/settings.json", ".claude/skills/t/SKILL.md", ".codex/agents/reviewer.toml", "CLAUDE.md" }
      .Select(k => "file/project/7031/" + k), keys);
    Assert.Equal("2 settings or guard files hold a password or key and stay on this PC.", pc.Adapter.SecretHeldLine);
    // The keeper ran first, on the project's own folder.
    Assert.Equal([Path.GetFullPath(FolderOf(Pc))], kept);

    // One that arrives holding a secret is not written; the same file without one is.
    var before = Snapshot(Pc);
    var secret = CloudBootFilesFormat.Records(Guid.NewGuid().ToString("D"), "file/project/7031/.gemini/settings.json", "project/7031", Guid.NewGuid().ToString("D"), [],
      Encoding.UTF8.GetBytes("{\"apiKey\": \"AIzaSyA1234567890abcdefghijklmnopqrstu\"}\n"), MacA, service.Now, Project, "primary");
    foreach (var op in secret) await pc.Adapter.ApplyAsync(op, new CloudImportOrigin(MacA, 1, null, false), default);
    Assert.Equal(before, Snapshot(Pc));
    Assert.Contains(pc.Adapter.Lines, l => l.Kind == "refused" && l.Path == ".gemini/settings.json");
    var plain = CloudBootFilesFormat.Records(Guid.NewGuid().ToString("D"), "file/project/7031/.gemini/settings.json", "project/7031", Guid.NewGuid().ToString("D"), [],
      Encoding.UTF8.GetBytes("{\"theme\": \"x\"}\n"), MacA, service.Now, Project, "primary");
    foreach (var op in plain) await pc.Adapter.ApplyAsync(op, new CloudImportOrigin(MacA, 1, null, false), default);
    Assert.Equal("{\"theme\": \"x\"}\n", Read(Pc, ".gemini/settings.json"));
  }

  [Fact]
  public async Task A_projects_files_wait_without_a_folder_then_arrive_when_it_has_one()
  {
    var (a, _) = await TwoMacs();
    var macFiles = Snapshot(MacA);
    var sent = service.Segments;
    var folders = new Dictionary<string, string>();
    var pc = Make(Pc, folders);
    await pc.Engine.SettledRoundAsync(default);
    // No folder for the project on this PC: nothing written anywhere, nothing sent, every file waits (kept).
    Assert.Empty(Snapshot(Pc));
    Assert.Equal(5, pc.Adapter.WaitingCount);
    Assert.All(pc.Adapter.Lines, l => Assert.Equal("waiting", l.Kind));
    Assert.Equal(sent, service.Segments);

    // A folder that is the user's own folder (or holds an AI account's folder) is never used.
    folders[Project] = Path.Combine(scratch, "profile");
    await pc.Engine.SettledRoundAsync(default);
    Assert.False(Directory.Exists(Path.Combine(scratch, "profile")));
    Assert.Equal(5, pc.Adapter.WaitingCount);

    // The project gets its folder here (7C-2): the files arrive, and still nothing is sent.
    folders[Project] = FolderOf(Pc);
    await pc.Engine.SettledRoundAsync(default);
    Assert.Equal(macFiles, Snapshot(Pc));
    Assert.Equal(0, pc.Adapter.WaitingCount);
    Assert.Equal(sent, service.Segments);
    await a.Engine.SettledRoundAsync(default);
    Assert.Equal(macFiles, Snapshot(MacA));
  }
}
