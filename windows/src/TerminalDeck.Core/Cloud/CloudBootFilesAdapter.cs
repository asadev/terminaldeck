using System.Text.Json;

namespace TerminalDeck.Core.Cloud;

// AI instruction files travelling on Windows (7C-3, inventory row I09, domain `brain/files/i09`): a project's CLAUDE.md,
// AGENTS.md, GEMINI.md, its setup files (`.claude/settings.json`, `.codex/hooks.json`, `.codex/config.toml`,
// `.gemini/settings.json`) and the text files of its `.claude/agents|skills|commands|hooks|rules`, `.agents`,
// `.codex/agents|skills`, `.gemini/agents|commands|hooks|skills` folders (setup travels, 19 Nov), by the Mac's own list
// (CloudBootFilesFormat). Record shapes, ids and the rules are the Mac's
// (td-mac-next BackendCloudBootFiles*.swift). The rules kept here on purpose:
// - Places: ONLY a project's folder on this PC, given by the project list (`projectFolders`, 7C-2). The Mac does not
//   sync the AI tools' own home folders (~/.claude, ~/.codex, ~/.gemini) in this version (NativeCloudBoot.swift), so
//   Windows does not either: a home record that arrives is kept and waits, and nothing is written into a home folder.
//   A project with no folder on this PC waits too ("no chosen folder"); a folder is never guessed. Agent instruction
//   text is not a boot file: it travels with the agents (I10, 7C-2).
// - Never sent and never written: one device's own files (`.local` in the name), MCP, permission and sign-in files,
//   hidden names, links, anything that is not text or is larger than 1 MB. An arriving record naming one is refused
//   before a byte is kept. A setup file whose text holds a key, token or password stays on this PC: it is not sent, and
//   one that arrives holding one is not written (`CloudBootFilesFormat.HoldsSecret`).
// - One setup for every AI (`SetupKeeper`, the app's AiSetupKeeper): before a project's files are looked at, its skills,
//   rule files, agents and guards are made the same for Claude, Codex and Gemini, so what it made travels in this look.
// - Nothing is sent before the whole feed was read once. Instruction files compare their actual change times even
//   on first arrival; replayed history is retained before its newest version is considered for placement.
// - One rule: two different texts of one file, the newer (the version's own time, clamped to [agreed time, now]) is
//   used on every device; the other text is kept (outside the folder, never sent) and listed. A file is written only
//   if it still holds exactly the bytes just read; otherwise nothing is written and it is tried again later.
// - A file that can run a command or grant tools (CloudBootFilesFormat.RunReasons) waits: Windows has no Accept step yet.
// - Removals follow the 15 Nov delete rule (CloudBootFilesDeleteRule.cs): by hand = "Not on this PC", an AI or an
//   explicit delete = Everywhere into the Bin; an arriving removal applies over exactly the version in use.

/// One line the Cloud page can show: a file written here from another device, a text kept, or a file that waits.
public sealed record CloudBootFilesLine(string Kind, string Place, string Path, string Device, string Why, string? Kept, long At);

public sealed partial class CloudBootFilesAdapter : ICloudSyncAdapter, ICloudDeleteOwning
{
  public const string WaitingFolder = "no-folder", WaitingHome = "home", WaitingAccept = "needs-accept", RefusedFolder = "home-folder";
  private readonly ICloudLedgerSlot slot;
  private readonly string retained;
  private readonly ICloudMemoryKeeper keeper;
  private readonly string deviceId;
  private readonly Func<long> localNow;
  private readonly Action<string> log;
  private long? hourlySaidAt;
  private readonly Func<IReadOnlyDictionary<string, string>>? projectFolders;
  private readonly IReadOnlyList<string> guarded;
  private readonly Func<bool> autoAccept;
  private IReadOnlyDictionary<string, string>? foldersNow;
  private State state;
  private bool dirty;
  private readonly CloudBootFilesNameCache nameRules = new();
  internal long NameRuleChecks => nameRules.Checks;

  /// Runs before each project folder is looked at (the app sets AiSetupKeeper.Align). Null in tests.
  public Action<string>? SetupKeeper { get; set; }
  /// Setup files left on this PC in the last look because their text holds a password or key.
  public int SecretHeldCount { get; private set; }
  /// The Cloud page's line for them, or null when there are none.
  public string? SecretHeldLine => SecretHeldCount > 0 ? CloudBootFilesFormat.SecretLine(SecretHeldCount) : null;

  /// `projectFolders`: project id (the id every device shares) → this PC's folder for that project's instruction files,
  /// null or missing = the project's files wait. `userProfile`: the folder whose AI homes a project folder may never be
  /// (or hold); `stateFolder`: this adapter's own folder, never inside a project folder.
  public CloudBootFilesAdapter(ICloudLedgerSlot slot, string retainedFolder, string deviceId, Func<IReadOnlyDictionary<string, string>>? projectFolders = null,
    Func<long>? localNow = null, ICloudMemoryKeeper? keeper = null, string? userProfile = null, string? stateFolder = null, bool autoAccept = false,
    Func<bool>? autoAcceptNow = null, CloudBootFilesDeleteOptions? delete = null, Action<string>? log = null)
  {
    CloudBytes.TransportId(deviceId);
    this.slot = slot; retained = retainedFolder; this.deviceId = deviceId; this.projectFolders = projectFolders;
    this.autoAccept = autoAcceptNow ?? (() => autoAccept);
    this.localNow = localNow ?? (() => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
    this.log = log ?? (_ => { });
    this.keeper = keeper ?? new CloudMemoryKeptInMemory();
    var profile = userProfile ?? Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
    var list = new List<string>();
    if (profile.Length > 0) list.AddRange(new[] { "", ".claude", ".codex", ".gemini", ".agents" }.Select(h => h.Length == 0 ? profile : Path.Combine(profile, h)));
    if (stateFolder is not null) list.Add(stateFolder);
    list.Add(retainedFolder);
    guarded = list;
    state = slot.Read() is { } bytes ? JsonSerializer.Deserialize<State>(bytes) ?? new State() : new State();
    if (!Guid.TryParse(state.StoreId, out _)) state.StoreId = Guid.NewGuid().ToString("D");
    InitDelete(delete);
  }

  /// One signed-in account on this PC: `<account>\sync\bootfiles.json` (this bookkeeping), `<account>\bootfiles\retained`
  /// (the Cloud's texts by fingerprint), `<account>\kept\instructions` (texts not in use). Never inside a project folder.
  /// `autoAccept`: "Automatically, with my account" (the Mac's setAutoAccept): an arrived file that could run something is
  /// written without a click; otherwise such a file waits for an accept.
  public static CloudBootFilesAdapter ForAccount(string accountFolder, string deviceId, Func<IReadOnlyDictionary<string, string>>? projectFolders = null,
    Func<bool>? autoAccept = null, CloudAnnounce? announce = null, Func<string, string?>? deviceName = null, string thisDeviceName = CloudDeleteWords.ThisPc, Action<string>? log = null) =>
    new(new CloudFileSlot(Path.Combine(accountFolder, "sync", "bootfiles.json")), Path.Combine(accountFolder, "bootfiles", "retained"), deviceId, projectFolders,
      keeper: new CloudMemoryKeptFolder(Path.Combine(accountFolder, "kept", "instructions")), stateFolder: accountFolder, autoAcceptNow: autoAccept,
      delete: new CloudBootFilesDeleteOptions(CloudBin.ForAccount(accountFolder), new CloudFileSlot(Path.Combine(accountFolder, "sync", "bootfiles-delete.json")),
        announce, deviceName, thisDeviceName, RunStartedAt: DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()), log: log);

  public IReadOnlyCollection<string> Domains => [CloudBootFilesFormat.Domain];

  // ---- Durable bookkeeping (one atomic file, saved once per pack) ----

  private sealed class Head
  {
    public string Version { get; set; } = ""; public string StoreId { get; set; } = ""; public string Key { get; set; } = ""; public string Hash { get; set; } = "";
    public List<string> Parents { get; set; } = []; public long CreatedAt { get; set; } public string Device { get; set; } = "";
    /// The delete rule: this version is a removal (the file is gone from the Cloud).
    public bool Removal { get; set; }
  }
  private sealed class PendingRemoval
  {
    public string Version { get; set; } = ""; public List<string> Parents { get; set; } = []; public long At { get; set; } public string Mac { get; set; } = "";
    public string StoreId { get; set; } = ""; public string Key { get; set; } = ""; public Dictionary<string, string> Fields { get; set; } = []; public bool Safe { get; set; }
  }
  private sealed class PathState
  {
    /// The fingerprint this PC's file and the Cloud last agreed on (null: never).
    public string? Base { get; set; }
    /// The version in use for this path (this PC's own, or the one that arrived and was written).
    public Head? Head { get; set; }
    public string? Stamp { get; set; }
    /// The one rule: this PC's edit is newer than a version made apart from it; it is recorded beside that one.
    public List<string>? NextParents { get; set; }
    /// The Cloud already holds a version of this path.
    public bool CloudHeld { get; set; }
  }
  private sealed class Arrived
  {
    public long Seq { get; set; } public string StoreId { get; set; } = ""; public string Key { get; set; } = ""; public string Version { get; set; } = "";
    public string Hash { get; set; } = ""; public string SourceId { get; set; } = ""; public string Relative { get; set; } = "";
    public List<string> Parents { get; set; } = []; public long CreatedAt { get; set; } public string Device { get; set; } = "";
    public int Count { get; set; } public long Bytes { get; set; } public Dictionary<int, string> Parts { get; set; } = [];
    public bool Done { get; set; } public bool Settled { get; set; } public string? Waiting { get; set; }
  }
  private sealed class Known { public string Hash { get; set; } = ""; public List<string> Parents { get; set; } = []; }
  private sealed class Line
  {
    public string Kind { get; set; } = ""; public string SourceId { get; set; } = ""; public string Relative { get; set; } = ""; public string Device { get; set; } = "";
    public string Why { get; set; } = ""; public string? Kept { get; set; } public long At { get; set; }
  }
  private sealed class State
  {
    public string StoreId { get; set; } = "";
    /// The whole feed was read once: before that nothing of this PC is captured (its first copy waits for the Cloud's).
    public bool FeedRead { get; set; }
    public long Seq { get; set; }
    public Dictionary<string, PathState> Paths { get; set; } = [];
    public Dictionary<string, Arrived> Versions { get; set; } = [];
    public Dictionary<string, Known> Known { get; set; } = [];
    public HashSet<string> Applied { get; set; } = [];
    public HashSet<string> RefusedRecords { get; set; } = [];
    public List<Line> Lines { get; set; } = [];
    /// The delete rule: about-records by the removal they speak for, refused ones, arrived removals that wait for their
    /// folder, and the two looks of files seen gone.
    public Dictionary<string, string> Abouts { get; set; } = [];
    public HashSet<string> RefusedAbouts { get; set; } = [];
    public Dictionary<string, PendingRemoval> PendingRemovals { get; set; } = [];
    public Dictionary<string, long> GoneAt { get; set; } = [];
    public Dictionary<string, long> GoneSeen { get; set; } = [];
    public long LastLook { get; set; }
  }
  private void Save() { slot.Write(JsonSerializer.SerializeToUtf8Bytes(state)); dirty = false; }
  private static string Pk(string sourceId, string relative) => sourceId + "\n" + relative;
  private PathState PathOf(string pk) => state.Paths.TryGetValue(pk, out var ps) ? ps : state.Paths[pk] = new PathState();

  public Task SettleAsync(CancellationToken ct)
  {
    foldersNow = null;
    if (dirty) Save();
    return Task.CompletedTask;
  }
  public bool FeedRead()
  {
    if (state.FeedRead) return false;
    state.FeedRead = true;
    Save();
    return true;
  }

  // ---- What the page shows ----

  public IReadOnlyList<CloudBootFilesLine> Lines =>
    state.Lines.Select(l => new CloudBootFilesLine(l.Kind, PlaceName(l.SourceId), l.Relative, l.Device, l.Why, l.Kept, l.At))
      .Concat(state.Versions.Values.Where(v => v.Done && !v.Settled && v.Waiting is not null).OrderBy(v => v.Seq)
        .Select(v => new CloudBootFilesLine("waiting", PlaceName(v.SourceId), v.Relative, v.Device, WaitingWhy(v.Waiting!), null, v.CreatedAt))).ToArray();
  public int WaitingCount => state.Versions.Values.Count(v => v.Done && !v.Settled && v.Waiting is not null);
  private static string PlaceName(string sourceId) =>
    CloudBootFilesFormat.ParseSourceId(sourceId) is { } p ? (CloudBootFilesFormat.Untoken(p.Token) ?? p.Token) : sourceId;
  private static string WaitingWhy(string code) => code switch
  {
    WaitingFolder => "waiting for this project's folder on this PC",
    WaitingHome => "AI account instruction files do not sync in this version",
    WaitingAccept => "this file can run a command or grant tools; it waits (accepting it is not on Windows yet)",
    RefusedFolder => "the project's folder is the home folder or holds an AI account's folder; nothing is written there",
    _ => "not written yet: " + code
  };
  private void AddLine(string kind, Arrived a, string why, string? kept) =>
    state.Lines.Add(new Line { Kind = kind, SourceId = a.SourceId, Relative = a.Relative, Device = a.Device, Why = why, Kept = kept, At = localNow() });

  // ---- Places ----

  private IReadOnlyDictionary<string, string> Folders() => foldersNow ??= projectFolders?.Invoke() ?? new Dictionary<string, string>();

  /// The Mac's S3 rule: a project folder may not be a drive root, the user's own folder, an AI account's folder or a
  /// folder holding one, nor hold this adapter's own folders.
  public bool FolderRefused(string folder)
  {
    string full;
    try
    {
      if (!Path.IsPathFullyQualified(folder)) return true;
      full = Path.TrimEndingDirectorySeparator(Path.GetFullPath(folder));
    }
    catch (Exception e) when (e is ArgumentException or NotSupportedException or PathTooLongException) { return true; }
    var root = Path.GetPathRoot(full);
    if (root is null || string.Equals(Path.TrimEndingDirectorySeparator(root), full, StringComparison.OrdinalIgnoreCase)) return true;
    foreach (var home in guarded)
    {
      string h;
      try { h = Path.TrimEndingDirectorySeparator(Path.GetFullPath(home)); }
      catch (Exception e) when (e is ArgumentException or NotSupportedException or PathTooLongException) { continue; }
      if (string.Equals(h, full, StringComparison.OrdinalIgnoreCase) || h.StartsWith(full + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase)) return true;
    }
    return false;
  }
  private string? FolderOf(string sourceId, out string why)
  {
    why = WaitingFolder;
    if (CloudBootFilesFormat.ParseSourceId(sourceId) is not { } place) return null;
    if (place.Kind != CloudBootFilesPlaceKind.Project) { why = WaitingHome; return null; }
    foreach (var (projectId, folder) in Folders())
    {
      if (CloudBootFilesFormat.Token(projectId) != place.Token || string.IsNullOrEmpty(folder)) continue;
      if (FolderRefused(folder)) { why = RefusedFolder; return null; }
      return Path.GetFullPath(folder);
    }
    return null;
  }

  // ---- Capture ----

  /// This PC's new and edited instruction files since the last capture, as new versions. Never a removal. Nothing
  /// before the whole feed was read once.
  public async Task<CloudCapture> CaptureAsync(Func<long> stampNow, CancellationToken ct)
  {
    foldersNow = null;
    if (!state.FeedRead) return CloudCapture.None;
    await turn.WaitAsync(ct);
    try { return await CaptureLockedAsync(stampNow, ct); }
    finally { turn.Release(); }
  }
  private async Task<CloudCapture> CaptureLockedAsync(Func<long> stampNow, CancellationToken ct)
  {
    var began = System.Diagnostics.Stopwatch.GetTimestamp();
    var visited = 0; var compared = 0;
    RetryRemovals();
    // Files that waited (for a folder, or for something in the way) are placed first, on the saved state.
    foreach (var group in state.Versions.Values.Where(v => v.Done && !v.Settled && v.Waiting is not WaitingHome)
      .GroupBy(v => Pk(v.SourceId, v.Relative)).ToArray())
    {
      ct.ThrowIfCancellationRequested();
      // Replay keeps every version, but makes one decision per path. Old intermediate text never runs.
      var waiting = group.Aggregate((a, b) => CloudBootFilesFormat.NewestInstructionFile(Time(a), Time(b), localNow()) == CloudBootFilesNewest.Arrived ? b : a);
      Place(waiting, null);
      if (waiting.Settled) foreach (var older in group.Where(v => v != waiting)) Settle(older);
    }
    if (dirty) Save();
    var before = JsonSerializer.SerializeToUtf8Bytes(state);
    var operations = new List<CloudOperation>();
    sentIntents.Clear();
    operations.AddRange(Intents(stampNow));
    var secretHeld = 0;
    nameRules.Prepare(Folders(), CloudBootFilesFormat.NameRuleMark());
    foreach (var (projectId, folder) in Folders())
    {
      if (string.IsNullOrEmpty(folder) || FolderRefused(folder)) continue;
      var root = Path.GetFullPath(folder);
      var sourceId = CloudBootFilesFormat.SourceId(CloudBootFilesPlaceKind.Project, projectId);
      if (!CloudBootFilesFormat.ValidSourceId(sourceId)) continue;
      // One setup for every AI first (19 Nov): what arrived and what changed here is made the same for every AI, so the
      // files it made travel in this same look. It writes only its own marked files and never throws for a file.
      SetupKeeper?.Invoke(root);
      visited++;
      var walk = CloudBootFilesDisk.Scan(root, CloudBootFilesPlaceKind.Project, nameRules.ForSource(projectId, CloudBootFilesPlaceKind.Project));
      foreach (var entry in walk.Files)
      {
        ct.ThrowIfCancellationRequested();
        var pk = Pk(sourceId, entry.Relative);
        var ps = PathOf(pk);
        var stamp = entry.Length.ToString(System.Globalization.CultureInfo.InvariantCulture) + ":" + entry.ModifiedTicks.ToString(System.Globalization.CultureInfo.InvariantCulture);
        if (marks.Mark(pk) is null && ps.Stamp == stamp && ps.Head is not null && ps.Base == ps.Head.Hash) continue;
        if (CloudBootFilesDisk.Read(root, entry.Relative).Bytes is not { } bytes || !CloudBootFilesFormat.IsText(bytes)) continue;
        // A setup file holding a password or key stays on this PC (counted); it stays in the walk, so it is never read
        // as removed either.
        if (CloudBootFilesFormat.HoldsSecret(CloudBootFilesPlaceKind.Project, entry.Relative, bytes)) { secretHeld++; continue; }
        var hash = CloudMemoryFormat.Hash(bytes);
        compared++;
        if (Reappeared(pk, root, entry.Relative, bytes, hash)) continue;
        ps.Stamp = stamp;
        if (ps.Head?.Hash == hash) { ps.Base = hash; continue; }
        Retain(hash, bytes);
        var parents = new List<string>();
        if (ps.NextParents is { } beside) parents.AddRange(beside);
        else if (ps.Head is { } head) parents.Add(head.Version);
        var storeId = ps.Head?.StoreId ?? state.StoreId;
        var key = ps.Head?.Key ?? "file/" + sourceId + "/" + entry.Relative;
        var now = stampNow();
        var modified = new DateTimeOffset(entry.ModifiedTicks, TimeSpan.Zero).ToUnixTimeMilliseconds();
        var createdAt = CloudBootFilesFormat.Clamp(modified, ps.Head?.CreatedAt, now);
        var version = CloudMemoryFormat.Uuid(storeId + "\n" + key + "\n" + string.Join(",", parents) + "\n" + hash + "\n" + createdAt.ToString(System.Globalization.CultureInfo.InvariantCulture));
        var records = CloudBootFilesFormat.Records(storeId, key, sourceId, version, parents, bytes, deviceId, createdAt, projectId, CloudBootFilesFormat.ProjectRoot);
        ps.Head = new Head { Version = version, StoreId = storeId, Key = key, Hash = hash, Parents = parents, CreatedAt = createdAt, Device = deviceId };
        ps.Base = hash;
        ps.NextParents = null;
        state.Known[pk + "\n" + version] = new Known { Hash = hash, Parents = parents };
        foreach (var record in records) state.Applied.Add(record.OpId);
        operations.AddRange(records);
      }
      operations.AddRange(await DeleteRulePassAsync(sourceId, root, walk, stampNow, ct));
    }
    state.LastLook = localNow();
    SecretHeldCount = secretHeld;
    var lookedAt = localNow();
    if (hourlySaidAt is not { } said || lookedAt < said || lookedAt - said >= 3_600_000)
    {
      hourlySaidAt = lookedAt;
      log("AI instruction files: the hourly look visited " + visited.ToString(System.Globalization.CultureInfo.InvariantCulture) + " of "
        + Folders().Count.ToString(System.Globalization.CultureInfo.InvariantCulture) + " folders, "
        + (compared == 0 ? "no files needed a comparison" : compared.ToString(System.Globalization.CultureInfo.InvariantCulture) + " files compared one by one")
        + ", " + System.Diagnostics.Stopwatch.GetElapsedTime(began).TotalSeconds.ToString("0.0", System.Globalization.CultureInfo.InvariantCulture) + " s");
    }
    var staged = state;
    state = JsonSerializer.Deserialize<State>(before)!;
    return new CloudCapture(operations, () => { state = staged; Save(); CommitDeletePass(); });
  }

  // ---- Apply ----

  public async Task ApplyAsync(CloudOperation op, CloudImportOrigin origin, CancellationToken ct)
  {
    await turn.WaitAsync(ct);
    try { await ApplyLocked(op, origin); }
    finally { turn.Release(); }
  }
  private Task ApplyLocked(CloudOperation op, CloudImportOrigin origin)
  {
    if (state.Applied.Contains(op.OpId)) return Task.CompletedTask;
    if (op.Domain != CloudBootFilesFormat.Domain) throw new CloudFailure("unsupported_format");
    if (CloudFileDeleteRecords.IsAbout(op))
    {
      dirty = true;
      TakeAbout(op, origin);
      state.Applied.Add(op.OpId);
      return Task.CompletedTask;
    }
    // Every rule first: a record that is not a boot file is refused before anything is kept or written.
    CloudBootFilesIncoming item;
    var refusal = "The instruction-file record cannot be read.";
    try { item = CloudBootFilesFormat.Describe(op, reason => refusal = reason); }
    catch (CloudFailure error) when (error.Code == "invalid_request")
    {
      dirty = true;
      if (state.RefusedRecords.Add(op.OpId)) state.Lines.Add(new Line { Kind = "refused", Device = origin.DeviceId, Why = refusal, At = localNow() });
      throw;
    }
    var pk = Pk(item.SourceId, item.Relative);
    // A name that differs only in letter case from one this PC already holds for the same place.
    var folded = item.Relative.ToUpperInvariant();
    foreach (var known in state.Paths.Keys)
      if (known.StartsWith(item.SourceId + "\n", StringComparison.Ordinal) && known != pk && known[(item.SourceId.Length + 1)..].ToUpperInvariant() == folded)
        throw new CloudFailure("invalid_request");
    dirty = true;
    if (item.Archive)
    {
      // A removal on another device: the delete rule (CloudBootFilesDeleteRule.cs).
      ApplyRemoval(item, origin);
      state.Applied.Add(op.OpId);
      return Task.CompletedTask;
    }
    var vk = item.StoreId + "\n" + item.Key + "\n" + item.Version;
    if (!state.Versions.TryGetValue(vk, out var a))
      state.Versions[vk] = a = new Arrived
      {
        Seq = ++state.Seq, StoreId = item.StoreId, Key = item.Key, Version = item.Version, Hash = item.Hash, SourceId = item.SourceId, Relative = item.Relative,
        Parents = item.Parents.ToList(), CreatedAt = op.CreatedAt, Device = op.OriginDevice, Count = item.Count, Bytes = item.Bytes
      };
    else if (a.Hash != item.Hash || a.Count != item.Count || !a.Parents.SequenceEqual(item.Parents)) throw new CloudFailure("id_reused");
    if (!a.Done)
    {
      var data = Convert.ToBase64String(item.Data);
      if (a.Parts.TryGetValue(item.Index, out var held) && held != data) throw new CloudFailure("id_reused");
      a.Parts[item.Index] = data;
      if (a.Parts.Count == a.Count)
      {
        var body = a.Parts.OrderBy(p => p.Key).SelectMany(p => Convert.FromBase64String(p.Value)).ToArray();
        if (body.LongLength != a.Bytes || CloudMemoryFormat.Hash(body) != a.Hash || !CloudBootFilesFormat.IsText(body))
        {
          state.Versions.Remove(vk);
          throw new CloudFailure("invalid_request");
        }
        a.Parts.Clear();
        a.Done = true;
        Retain(a.Hash, body);
        state.Known[pk + "\n" + a.Version] = new Known { Hash = a.Hash, Parents = a.Parents.ToList() };
        PathOf(pk).CloudHeld = true;
        // Read the complete first feed before writing any historical intermediate version.
        if (state.FeedRead && !origin.Late) Place(a, body); else a.Waiting = "history";
      }
    }
    state.Applied.Add(op.OpId);
    return Task.CompletedTask;
  }

  private string RetainedPath(string hash) => Path.Combine(retained, hash);
  private void Retain(string hash, byte[] body)
  {
    var path = RetainedPath(hash);
    if (File.Exists(path)) return;
    new CloudFileSlot(path).Write(body);
  }
  private byte[]? Retained(string hash)
  {
    try { return File.ReadAllBytes(RetainedPath(hash)) is var bytes && CloudMemoryFormat.Hash(bytes) == hash ? bytes : null; }
    catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return null; }
  }

  /// Places one complete version that arrived: into its project's folder on this PC, or it waits.
  private void Place(Arrived a, byte[]? body)
  {
    dirty = true;
    body ??= Retained(a.Hash);
    if (body is null) { a.Waiting = "unreadable"; return; }
    if (FolderOf(a.SourceId, out var why) is not { } root) { a.Waiting = why; return; }
    Decide(a, root, body);
  }

  private static CloudBootFilesVersionTime Time(Head h) => new(h.CreatedAt, h.Device, h.Parents.Count == 0);
  private static CloudBootFilesVersionTime Time(Arrived a) => new(a.CreatedAt, a.Device, a.Parents.Count == 0);
  private static Head HeadOf(Arrived a) => new() { Version = a.Version, StoreId = a.StoreId, Key = a.Key, Hash = a.Hash, Parents = a.Parents.ToList(), CreatedAt = a.CreatedAt, Device = a.Device };
  private static void Settle(Arrived a) { a.Waiting = null; a.Settled = true; }
  private static void Agree(PathState ps, Arrived a)
  {
    ps.Base = a.Hash;
    if (ps.Head?.Hash != a.Hash) ps.Head = HeadOf(a);
    ps.Stamp = null;
    Settle(a);
  }
  /// True when `ancestor` is an earlier version of `of` (followed through the versions this PC knows).
  private bool IsAncestor(string pk, string ancestor, string of)
  {
    var seen = new HashSet<string>(StringComparer.Ordinal);
    var frontier = new Stack<string>([of]);
    for (var steps = 0; frontier.Count > 0 && steps < 4096; steps++)
      if (state.Known.TryGetValue(pk + "\n" + frontier.Pop(), out var k))
        foreach (var parent in k.Parents)
        {
          if (parent == ancestor) return true;
          if (seen.Add(parent)) frontier.Push(parent);
        }
    return false;
  }
  /// The next version of the text this PC holds: made on top of this PC's version, or of a version with these bytes.
  private bool Descends(string pk, Arrived a, Head head, string localHash) =>
    a.Parents.Contains(head.Version) || a.Parents.Any(p => state.Known.TryGetValue(pk + "\n" + p, out var k) && k.Hash == localHash);

  /// The decision for one path (CloudBootFilesRules.step + the one rule + rule J), then the only write into a folder.
  private void Decide(Arrived a, string root, byte[] body)
  {
    var pk = Pk(a.SourceId, a.Relative);
    var ps = PathOf(pk);
    // An earlier version of what this PC already uses: nothing to do.
    if (ps.Head is { } current && (current.Version == a.Version || IsAncestor(pk, a.Version, current.Version))) { Settle(a); return; }
    // A setup file that holds a password or key is never written from plain records (the sender holds it back too).
    if (CloudBootFilesFormat.HoldsSecret(CloudBootFilesPlaceKind.Project, a.Relative, body))
    {
      Settle(a);
      AddLine("refused", a, "it holds a password or key; it is not written on this PC", null);
      return;
    }
    if (MarkedArrival(a, root, body)) return;
    var found = CloudBootFilesDisk.Read(root, a.Relative);
    if (found.Blocked is { } blocked) { a.Waiting = "blocked:" + blocked; return; }
    var local = found.Bytes;
    var localHash = local is null ? null : CloudMemoryFormat.Hash(local);
    if (localHash == a.Hash) { Agree(ps, a); return; }
    var mayWrite = autoAccept() || CloudBootFilesFormat.RunReasons(a.Relative, body).Count == 0;
    var now = localNow();
    var label = a.SourceId.Replace('/', '-') + "/" + a.Relative;
    if (local is null)
    {
      // Removed here since: it stays removed (removals are not in this slice); the arrived text is kept and listed.
      if (ps.Base is not null) { Settle(a); AddLine("kept-version", a, "removed on this PC; the text from another device is kept, not written", keeper.Keep(label, body, a.Device, now)); return; }
      if (!mayWrite) { a.Waiting = WaitingAccept; return; }
      try { CloudBootFilesDisk.Create(root, a.Relative, body); }
      catch (CloudBootFilesDisk.Stop stop) { a.Waiting = "blocked:" + stop.Reason; return; }
      CloudBootFilesDisk.SetModified(root, a.Relative, Math.Min(a.CreatedAt, now));
      Agree(ps, a);
      AddLine("created", a, "written from another device", null);
      return;
    }
    bool useArrived, next = false;
    if (ps.Head is not null && localHash == ps.Base)
    {
      next = Descends(pk, a, ps.Head, localHash!);
      useArrived = CloudBootFilesFormat.NewestInstructionFile(Time(ps.Head), Time(a), now) == CloudBootFilesNewest.Arrived;
    }
    else
    {
      // Edited here since the last capture: the newer of the two edits is used.
      var localAt = CloudBootFilesFormat.Clamp(CloudBootFilesDisk.ModifiedMs(root, a.Relative) ?? now, ps.Head?.CreatedAt, now);
      useArrived = CloudBootFilesFormat.NewestInstructionFile(new(localAt, deviceId), Time(a), now) == CloudBootFilesNewest.Arrived;
      if (!useArrived) ps.NextParents = a.Parents.ToList();
    }
    if (!useArrived)
    {
      Settle(a);
      AddLine("other-version", a, "another device's text; this PC's is newer and stays in use", keeper.Keep(label, body, a.Device, now));
      return;
    }
    if (!mayWrite) { a.Waiting = WaitingAccept; return; }
    var kept = keeper.Keep(label, local, "this PC", now);
    try { CloudBootFilesDisk.Replace(root, a.Relative, body, localHash!); }
    catch (CloudBootFilesDisk.Stop stop) { a.Waiting = "blocked:" + stop.Reason; return; }
    CloudBootFilesDisk.SetModified(root, a.Relative, Math.Min(a.CreatedAt, now));
    Agree(ps, a);
    ps.NextParents = null;
    AddLine(next ? "updated" : "replaced", a, next ? "updated from another device"
      : "this PC's text is kept; the newer text from another device is in use", kept);
  }
}
