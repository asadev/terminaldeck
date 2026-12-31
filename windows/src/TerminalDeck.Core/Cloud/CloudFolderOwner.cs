using System.Globalization;
using System.Text.Json;

namespace TerminalDeck.Core.Cloud;

// Lane F (15 Nov): the Cloud folder (`%USERPROFILE%\Terminal Deck Cloud`, row I24) and, run a second time over the
// app's own store, his artifacts (row I23), ported one to one from the Mac's BackendCloudFolder.swift.
//
// The engine is NEVER given his folder: it works on this PC's private copy (`<state>\copy`; NTFS has no clones, so it
// is a plain copy, bounded by the folder's own 1 GB cap and the disk floor). Everything between his folder and the copy
// goes through this owner, one file at a time, by three fingerprints: the file in the folder, the copy, and the bytes
// both last agreed on (`Base`).
//
//     folder --(rules; quiet 3 s; at most once a minute per busy file; removals: explicit intent or witnessed AI only)--> copy --engine--> Cloud
//     Cloud --engine (refusals first)--> copy --(the one rule; older bytes kept 30 days; removals to the Bin)--> folder
//
// The safety law, for his files:
// - Nothing in the folder is overwritten or removed by sync without a way back: replaced bytes go to the 30-day keeper
//   and removed files to its Bin BEFORE the folder is touched, and a safety copy of the folder is made before the first
//   such change on this PC.
// - Two different files with one name: the newer is used, the other is kept as a version he can open.
// - By-hand disappearance is local only ("Not on this PC"). Explicit and witnessed AI removals travel, with no question.
//   Arriving removals apply over the exact version removed, after keeper and safety copies.
// - A PC that joins sends nothing of its own until it has read the Cloud (`MarkCloudRead`), and the whole kind sends
//   nothing until every computer of the account announced it understands it (`everyDeviceUnderstands`).
public sealed partial class CloudFolderOwner : ICloudSyncAdapter, ICloudDeleteOwning
{
  public const string EngineRefusal = "Refused: the record does not match its own description.";
  public const string NotCarried = "Refused: this file does not travel in the Cloud folder.";
  public const string DiskLowRefusal = "Waiting: this PC has less than 2 GB free. It is tried again later.";
  /// 21 Nov (Mac 0.23.4 disk fault): a kind with a floor of its own (project folders: 5 GB) records nothing new under it.
  public const string RecordDiskLowLine = "This PC has less than 5 GB free, so new and changed files wait here until there is more room.";

  public CloudFileKind Profile { get; }
  /// His folder on this PC (for artifacts: the app's own store of them; for project folders: unused, see `Roots`).
  public string Folder { get; }
  /// Where its paths live: `Folder` alone, or many project folders (CloudFileKind.ProjectFolders).
  public CloudFolderRoots Roots => filesAt;
  private readonly CloudFolderRoots filesAt;
  private readonly CloudFolderLocalPaths localPaths;
  private readonly Dictionary<string, CloudFolderLocalPaths.Permission> permissions = new(StringComparer.Ordinal);
  public string DeviceId { get; }
  public string StateRoot { get; }
  private readonly CloudBin keeper;
  private readonly Func<long> now;
  private readonly Func<long?> freeDisk;
  private readonly Action<string> log;
  private Func<bool> everyDeviceUnderstands;
  private Func<IReadOnlyList<string>> whoWaits = () => [];
  private Func<long?> roomLeft = () => null;
  private Func<string, string?> deviceName = _ => null;
  private Func<bool> deleteRuleOpen = () => false;
  private Func<string, bool> deleteRuleAnnounced = _ => true;
  private Func<long?> serviceNow = () => null;
  private CloudDeleteWitnessSlot witness = CloudDeleteWitnessSlot.Shared;
  private CloudDayBudget? dayBudget;
  private bool roomLow;
  private readonly SemaphoreSlim busy = new(1, 1);
  private CloudFolderEngine? built;
  private CloudDeleteState? deleteStateMade;
  private readonly CloudFileSlot slot;
  private readonly OwnerState state;
  private byte[]? savedState;
  private long spaceRevision;
  internal string SpaceRevision => Interlocked.Read(ref spaceRevision).ToString(CultureInfo.InvariantCulture) + ":" + (built?.SpaceRevision ?? 0).ToString(CultureInfo.InvariantCulture);
  private IReadOnlyDictionary<string, CloudFolderWalk.Entry>? lastObservedFiles;
  private long lastObservedAt;
  private readonly bool startedFresh;
  private bool dirty = true;
  /// Bytes recorded and not yet handed to the sync (read once per look, then counted up; see CloudFileKind.UnsentCapBytes).
  private long unsentBytes;
  private bool diskRead;
  private long diskAtStart, diskReserved;
  /// More of this PC's journal waits to be handed over (the sync takes the next batch in the same round).
  private volatile bool more;
  private long lastFullLook;
  private bool hurry;
  private string? lastPlacementPath;
  private readonly HashSet<string> copyTouched = new(StringComparer.Ordinal);
  private long? copyLookedAt;
  private FileSystemWatcher? watcher;
  private List<FileSystemWatcher> rootWatchers = [];
  private int unwatchedRoots;
  private readonly Dictionary<string, string> placementWaits = new(StringComparer.Ordinal);
  private Timer? looper;

  /// Something of this PC is ready to be sent (the wiring asks the sync for a round).
  public event Action? Changed;
  /// Tests only: runs between reading a file's bytes and reading its size and time again (a writer still at work).
  public Action<string>? AfterReadForTests { get; set; }
  /// Tests only: a checkout/root changes after bytes were read, immediately before the final permission check.
  public Action<string>? BeforeMutationForTests { get; set; }
  /// Tests only: a named point of a removal where a crash is simulated by throwing.
  public Action<string>? CrashPointForTests { get; set; }

  private sealed class BaseRow { public string Hash { get; set; } = ""; public long Bytes { get; set; } public long Modified { get; set; } public long Changed { get; set; } }
  private sealed class SeenRow { public long Bytes { get; set; } public long Modified { get; set; } public long ChangedAt { get; set; } public long SentAt { get; set; } public int Streak { get; set; } }
  private sealed class LineRow { public string Device { get; set; } = ""; public long KeptUntil { get; set; } public long At { get; set; } }
  private sealed class DayRow { public long Day { get; set; } public int Count { get; set; } }
  private sealed class RecoveryBoundary { public long? At { get; set; } }
  private sealed class ArrivalRow { public string Path { get; set; } = ""; public bool CaseClash { get; set; } }
  private sealed class OwnerState
  {
    public Dictionary<string, string> Roots { get; set; } = [];
    public Dictionary<string, BaseRow> Base { get; set; } = [];
    public Dictionary<string, SeenRow> Seen { get; set; } = [];
    public Dictionary<string, long> Gone { get; set; } = [];
    public Dictionary<string, LineRow> Lines { get; set; } = [];
    public Dictionary<string, string> Control { get; set; } = [];
    public HashSet<string> Arrived { get; set; } = [];
    public Dictionary<string, ArrivalRow> ArrivalVersions { get; set; } = [];
    public List<StreamKept> StreamVersions { get; set; } = [];
    public Dictionary<string, long> Presence { get; set; } = [];
    public Dictionary<string, DayRow> DayCount { get; set; } = [];
    public CloudFileDeleteBook Delete { get; set; } = new();
  }

  /// - `folder`: his Cloud folder (`CloudFolderFormat.DefaultFolder()`; a scratch folder in tests).
  /// - `stateRoot`: this account's Cloud folder state (`<account>\cloud-folder`), never inside `folder`.
  /// - `keeper`: the account's ONE keeper and Bin (`CloudBin.ForAccount`), shared with every other kind's owner.
  /// - `now`: the sync's service clock, falling back to this PC's clock.
  public CloudFolderOwner(string deviceId, string folder, string stateRoot, CloudBin keeper, Func<bool> everyDeviceUnderstands, CloudFileKind? kind = null,
    Func<long?>? freeDisk = null, Func<long>? now = null, Action<string>? log = null, CloudFolderRoots? roots = null)
  {
    if (!CloudDeleteText.IsUuid(deviceId) || !Path.IsPathFullyQualified(folder) || !Path.IsPathFullyQualified(stateRoot)) throw new CloudFailure("invalid_request");
    var mine = Path.TrimEndingDirectorySeparator(Path.GetFullPath(folder));
    var held = Path.TrimEndingDirectorySeparator(Path.GetFullPath(stateRoot));
    if (string.Equals(mine, held, StringComparison.OrdinalIgnoreCase) || held.StartsWith(mine + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase)
      || mine.StartsWith(held + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase)) throw new CloudFailure("unsafe_configuration");
    DeviceId = deviceId.ToLowerInvariant(); Folder = mine; StateRoot = held; this.keeper = keeper;
    filesAt = roots ?? new CloudFolderRoots(mine);
    localPaths = new(filesAt);
    Profile = kind ?? CloudFileKind.CloudFolder;
    this.everyDeviceUnderstands = everyDeviceUnderstands;
    this.now = now ?? (() => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
    this.freeDisk = freeDisk ?? (() => CloudFolderDisk.FreeBytes(held));
    this.log = log ?? (_ => { });
    slot = new CloudFileSlot(Path.Combine(held, "folder.json"));
    var bytes = slot.Read();
    savedState = bytes;
    state = bytes is not null ? JsonSerializer.Deserialize<OwnerState>(bytes) ?? new OwnerState() : new OwnerState();
    // Kept beside the state folder: recreating that folder must not turn his newer files into losing first copies.
    var boundarySlot = new CloudFileSlot(held + ".recovery.json");
    var savedBoundary = boundarySlot.Read();
    var boundary = savedBoundary is null ? new RecoveryBoundary() : JsonSerializer.Deserialize<RecoveryBoundary>(savedBoundary) ?? new RecoveryBoundary();
    if (bytes is null && (savedBoundary is not null || Directory.Exists(CopyRoot))) boundary.At = this.now();
    startedFresh = boundary.At is not null;
    if (savedBoundary is null || bytes is null) boundarySlot.Write(JsonSerializer.SerializeToUtf8Bytes(boundary));
    ForgetFormerRoots(filesAt.All);
  }
  public void SetEveryDeviceUnderstands(Func<bool> check) => everyDeviceUnderstands = check;
  public void SetWhoWaits(Func<IReadOnlyList<string>> names) => whoWaits = names;
  public void SetRoomLeft(Func<long?> read) => roomLeft = read;
  public void SetDeviceName(Func<string, string?> read) => deviceName = read;
  public void SetDayBudget(CloudDayBudget? budget) => dayBudget = budget;
  public void SetDeleteRuleGate(Func<bool> gate) => deleteRuleOpen = gate;
  public void SetDeleteRuleAnnounced(Func<string, bool> read) => deleteRuleAnnounced = read;
  public void SetDeleteWitness(CloudDeleteWitnessSlot slot) => witness = slot;
  /// The sync's service clock (null while not known): the daily sweep runs only on it.
  public void SetServiceNow(Func<long?> read) => serviceNow = read;

  // ---- One job at a time ----

  private async Task Enter() { await busy.WaitAsync(); permissions.Clear(); diskRead = false; diskReserved = 0; }
  private void Leave() => busy.Release();

  private CloudFolderLocalPaths.Permission? Permission(string path)
  {
    if (Profile.Refusal(path) is not null || localPaths.For(path) is not { } permission) return null;
    permissions[path] = permission;
    return permission;
  }
  private bool Permitted(string path) => permissions.TryGetValue(path, out var saved) ? saved.IsCurrent : Permission(path)?.IsCurrent == true;
  private bool FinalPermission(string path) { BeforeMutationForTests?.Invoke(path); return Permitted(path); }
  private CloudFolderDisk.Found ReadLocal(string path) => Permission(path) is not null ? filesAt.Read(path) : CloudFolderDisk.Found.Blocked;
  private void WriteLocal(string path, byte[] bytes, string? expecting)
  {
    if (!Permitted(path) || filesAt.Locate(path) is not { } place) throw new CloudFailure("version_changed");
    CloudFolderDisk.Write(place.Root, place.Relative, bytes, expecting, () => FinalPermission(path));
  }
  private void RemoveLocal(string path, string expecting)
  {
    if (!Permitted(path) || filesAt.Locate(path) is not { } place) throw new CloudFailure("version_changed");
    CloudFolderDisk.Remove(place.Root, place.Relative, expecting, () => FinalPermission(path));
  }
  private void WriteCopy(string path, byte[] bytes, string? expecting)
  {
    CloudFolderDisk.Write(CopyRoot, path, bytes, expecting, () => FinalPermission(path));
    copyTouched.Add(path);
  }
  private void RemoveCopy(string path, string expecting)
  {
    CloudFolderDisk.Remove(CopyRoot, path, expecting, () => FinalPermission(path));
    copyTouched.Add(path);
  }
  private void SetLocalModified(string path, long at) { if (Permitted(path)) filesAt.SetModified(path, at); }

  // ---- State ----

  private void CompareCopy(CloudFolderEngine engine, IReadOnlyCollection<string>? paths = null)
  {
    if (paths is not null) { engine.ReconcileAll(paths); copyTouched.ExceptWith(paths); return; }
    var t = now();
    var whole = hurry || copyTouched.Count > 2000 || copyLookedAt is not { } last || t < last || t - last >= 300_000;
    if (!whole && copyTouched.Count == 0) return;
    engine.ReconcileAll(whole ? null : copyTouched.ToArray());
    copyTouched.Clear();
    if (whole) copyLookedAt = t;
  }

  private void Save()
  {
    var bytes = JsonSerializer.SerializeToUtf8Bytes(state);
    if (savedState is null || !bytes.AsSpan().SequenceEqual(savedState)) { slot.Write(bytes); savedState = bytes; Interlocked.Increment(ref spaceRevision); }
    built?.Save();
  }
  public string? Control(string key) => state.Control.GetValueOrDefault(key);
  public void SetControl(string key, string? value) { if (value is null) state.Control.Remove(key); else state.Control[key] = value; }
  private BaseRow? Base(string path) => state.Base.GetValueOrDefault(path);
  private void SetBase(string path, string? hash, long bytes = 0, long modified = 0)
  {
    if (hash is null) { state.Base.Remove(path); return; }
    var changed = filesAt.StampOf(path)?.Changed ?? 0;
    if (Base(path) is { } held && held.Hash == hash && held.Bytes == bytes && held.Modified == modified && held.Changed == changed) return;
    state.Presence[path] = now();
    state.Base[path] = new BaseRow { Hash = hash, Bytes = bytes, Modified = modified, Changed = changed };
  }
  private void SetBase(string path, byte[] bytes, long modified) => SetBase(path, CloudMemoryFormat.Hash(bytes), bytes.LongLength, modified);
  public string CopyRoot => Path.Combine(StateRoot, "copy");
  private CloudDeleteState DeleteState() => deleteStateMade ??= new CloudDeleteState(new CloudFileSlot(Path.Combine(StateRoot, "delete-state.json")));
  private CloudFileDeleteBook Book => state.Delete;

  /// The file engine over this PC's private copy. Makes only the copy folder.
  public CloudFolderEngine Core()
  {
    if (built is not null) return built;
    Directory.CreateDirectory(CopyRoot);
    return built = new CloudFolderEngine(Path.Combine(StateRoot, "engine"), CopyRoot, DeviceId, Profile.InventoryRow, Profile.SourceId, now);
  }
  /// The rules are asked again for every arriving path: a refused one is kept unread, never written. A name that differs
  /// only by capitals from a file here is never written over it: the owner keeps it BESIDE it under a plain new name.
  private CloudFolderEngine.Placement Projection(string relative, byte[] bytes) => ProjectionSize(relative, bytes.LongLength);
  private CloudFolderEngine.Placement ProjectionSize(string relative, long bytes)
  {
    if (Profile.Refusal(relative) is not null || bytes > Profile.MaximumFileBytes || CloudFolderRules.WindowsCannotHold(relative)) return new(false, "not-carried");
    if (Permission(relative) is not { } permission) return new(false, "local-excluded");
    if (CloudFolderDisk.CaseClash(CopyRoot, relative) || filesAt.CaseClash(relative)) return new(false, "case-clash");
    return new(true, null, () => { BeforeMutationForTests?.Invoke(relative); return permission.IsCurrent; });
  }

  public string ItemKey(string path) => Profile.KeeperKind + ":" + path;
  private string MineKey(string path) => ItemKey(path) + "|mine";
  public static string Name(string path) => path.Split('/').Last();
  /// The folder inside the Cloud folder, said as names ("Plans › 2026"); null at the top.
  public static string? Place(string path)
  {
    var parts = path.Split('/');
    return parts.Length > 1 ? string.Join(" › ", parts[..^1]) : null;
  }
  private bool FolderPresent() => filesAt.IsMany ? filesAt.All.Count > 0 : CloudFolderDisk.IsPlainFolder(Folder);
  private static string Hash(byte[] bytes) => CloudMemoryFormat.Hash(bytes);
  private void Report(Exception error) => log(Profile.Label + ": " + (error is CloudFailure f ? f.Code : error.GetType().Name));

  // ---- Joining the sync ----

  /// Watches his folder (file events, and a look every 2 seconds; project folders: one watcher per project folder and a
  /// look every 10 seconds). Nothing of this PC is recorded until `MarkCloudRead` and the gate is open.
  public void StartWatching()
  {
    if (looper is not null) return;
    if (filesAt.IsMany) WatchRoots();
    else
      try
      {
        if (FolderPresent())
        {
          watcher = new FileSystemWatcher(Folder) { IncludeSubdirectories = true, NotifyFilter = NotifyFilters.FileName | NotifyFilters.DirectoryName | NotifyFilters.LastWrite | NotifyFilters.Size };
          watcher.Changed += (_, _) => dirty = true; watcher.Created += (_, _) => dirty = true; watcher.Deleted += (_, _) => dirty = true; watcher.Renamed += (_, _) => dirty = true;
          watcher.Error += (_, _) => dirty = true;
          watcher.EnableRaisingEvents = true;
        }
      }
      catch (Exception e) when (e is IOException or ArgumentException or UnauthorizedAccessException) { watcher = null; }
    var pause = TimeSpan.FromSeconds(Profile.LookSeconds);
    looper = new Timer(_ => _ = LookIfDueAsync(), null, pause, pause);
  }
  /// Sign-out or a closed gate: nothing is read, sent or written after this returns. Nothing is deleted.
  public void StopWatching()
  {
    looper?.Dispose(); looper = null;
    watcher?.Dispose(); watcher = null;
    foreach (var one in rootWatchers) one.Dispose();
    rootWatchers = [];
  }
  /// Project folders: one watcher per project folder on this PC. Builds and checkouts (`code`, `node_modules`, ...)
  /// change all the time and never travel: their events never wake a look.
  private void WatchRoots()
  {
    foreach (var one in rootWatchers) one.Dispose();
    var made = new List<FileSystemWatcher>();
    foreach (var root in filesAt.All.Values.Order(StringComparer.OrdinalIgnoreCase))
    {
      FileSystemWatcher? one = null;
      try
      {
        if (!CloudProjectFoldersRules.RealFolder(root)) continue;
        one = new FileSystemWatcher(root) { IncludeSubdirectories = true, NotifyFilter = NotifyFilters.FileName | NotifyFilters.DirectoryName | NotifyFilters.LastWrite | NotifyFilters.Size };
        void Nudge(string? name)
        {
          if (name is null || !name.Split('\\', '/').Any(part => CloudProjectFoldersRules.NeverFolders.Contains(part.ToLowerInvariant()))) dirty = true;
        }
        one.Changed += (_, e) => Nudge(e.Name); one.Created += (_, e) => Nudge(e.Name); one.Deleted += (_, e) => Nudge(e.Name); one.Renamed += (_, e) => Nudge(e.Name);
        one.Error += (_, _) => dirty = true;
        one.EnableRaisingEvents = true;
        made.Add(one);
      }
      catch (Exception e) when (e is IOException or ArgumentException or UnauthorizedAccessException)
      {
        one?.Dispose();
      }
    }
    rootWatchers = made;
    var without = filesAt.All.Count - made.Count;
    if (without != unwatchedRoots)
    {
      unwatchedRoots = without;
      log(without == 0 ? Profile.Label + ": every project folder is watched again"
        : Profile.Label + ": no file events for " + without.ToString(CultureInfo.InvariantCulture) + " project folders; their changes are found at the regular look");
    }
  }
  /// Project folders: the projects on this PC changed (added, moved, given a folder). Their files are looked at next.
  public void SetRoots(IReadOnlyDictionary<string, string> next)
  {
    if (!filesAt.IsMany || filesAt.Same(next)) return;
    ForgetFormerRoots(next, filesAt.All.Keys.Where(key => !next.ContainsKey(key)));
    filesAt.Set(next);
    if (looper is not null) WatchRoots();
    dirty = true;
  }

  // Agreement describes the file in one local folder. It cannot grant replacement/removal authority in a different
  // folder selected while this app was closed. Keep absent projects' root identities until they return.
  private void ForgetFormerRoots(IReadOnlyDictionary<string, string> next, IEnumerable<string>? removed = null)
  {
    if (!filesAt.IsMany) return;
    var changed = new HashSet<string>(removed ?? [], StringComparer.Ordinal);
    foreach (var (key, root) in next)
    {
      var full = Path.TrimEndingDirectorySeparator(Path.GetFullPath(root));
      if (state.Roots.TryGetValue(key, out var before) && !string.Equals(before, full, StringComparison.OrdinalIgnoreCase)) changed.Add(key);
      state.Roots[key] = full;
    }
    foreach (var key in changed)
    {
      var prefix = key + "/";
      foreach (var path in state.Base.Keys.Where(p => p.StartsWith(prefix, StringComparison.Ordinal)).ToArray()) state.Base.Remove(path);
      foreach (var path in state.Seen.Keys.Where(p => p.StartsWith(prefix, StringComparison.Ordinal)).ToArray()) state.Seen.Remove(path);
      foreach (var path in state.Gone.Keys.Where(p => p.StartsWith(prefix, StringComparison.Ordinal)).ToArray()) state.Gone.Remove(path);
      foreach (var path in state.Presence.Keys.Where(p => p.StartsWith(prefix, StringComparison.Ordinal)).ToArray()) state.Presence.Remove(path);
    }
    if (changed.Count > 0) { lastObservedFiles = null; dirty = true; }
  }
  /// The first pull has returned: this PC has read the Cloud, so its own files may be recorded now. Kept.
  public void MarkCloudRead() { SetControl("cloudRead", "1"); Save(); }
  public bool HasReadCloud() => Control("cloudRead") == "1";
  /// Sync now: everything waiting goes at once (busy files too).
  public async Task SendNowAsync()
  {
    hurry = true;
    dirty = true;
    await LookIfDueAsync();
    hurry = false;
  }

  public async Task LookIfDueAsync()
  {
    var t = now();
    var pending = state.Seen.Any(s => Base(s.Key) is not { } b || b.Bytes != s.Value.Bytes || b.Modified != s.Value.Modified) || state.Gone.Count > 0;
    // The daily sweep runs once a day.
    var swept = long.TryParse(Control("sweptAt"), NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture, out var s) ? s : (long?)null;
    if (swept is null || t - swept < 0 || t - swept >= CloudFolderFormat.Day)
    {
      try { if (await SweepDailyAsync()) { SetControl("sweptAt", t.ToString(CultureInfo.InvariantCulture)); Save(); } }
      catch (Exception e) when (e is CloudFailure or IOException or UnauthorizedAccessException) { Report(e); }
    }
    if (!(dirty || pending || t - lastFullLook >= 300_000)) return;
    dirty = false;
    lastFullLook = t;
    try { await LookAsync(); } catch (Exception e) when (e is CloudFailure or IOException or UnauthorizedAccessException or CloudDeleteRuleException) { Report(e); }
  }

  // ---- Folder -> copy (this PC's own changes) ----

  /// One reliable look: record changes, mark by-hand absences and journal intended removals.
  public async Task LookAsync()
  {
    await Enter();
    try { await LookBody(); }
    finally { Save(); Leave(); }
  }

  private async Task LookBody()
  {
    if (!HasReadCloud()) return;
    if (!everyDeviceUnderstands())
    {
      var waiting = whoWaits();
      SetControl("gateWaiting", waiting.Count == 0 ? null : string.Join("\n", waiting));
      return;
    }
    SetControl("gateWaiting", null);
    var engine = Core();
    var journalBefore = engine.LastSeq;
    // An arrived removal half applied before a crash is finished before anything reconciles.
    FinishArrivedRemovals(engine);
    var walk = filesAt.Walk(Profile);
    var t = now();
    // Each saved intent on its own; nothing here can stop the look.
    RecoverDeleteIntents(engine);
    var hadFiles = state.Base.Count > 0;
    // Project folders: an unreadable item never stops another file's independently checked removal.
    var unavailable = filesAt.IsMany ? filesAt.All.Count == 0 || walk.Files.Count == 0 && hadFiles
      : !walk.Present || !walk.Reliable || walk.Files.Count == 0 && hadFiles;
    SetControl("folderMissing", unavailable ? "1" : null);
    if (unavailable)
    {
      // The next reliable root starts a fresh pair of absent looks.
      state.Gone.Clear();
      lastObservedFiles = null;
      return;
    }
    NotePresence(walk, t);
    // Windows had no Cloud folder before the delete rule: there is no older state to switch over.
    SetControl("deleteRuleMigrated", "1");
    RetryRemovalHeads(engine);
    WithdrawCloudRemovals(engine);
    var full = walk.Bytes > Profile.MaximumFolderBytes;
    SetControl("folderFull", full ? "1" : null);
    SetControl("tooLarge", walk.Skipped.TryGetValue(CloudFolderSkip.TooLarge, out var large) ? large.ToString(CultureInfo.InvariantCulture) : null);
    SetControl("secretNames", walk.SecretNames.Count == 0 ? null : string.Join("\n", walk.SecretNames));
    SetControl("spellingNames", walk.SpellingNames.Count == 0 ? null : string.Join("\n", walk.SpellingNames));
    CheckDisk();
    roomLow = Profile.ObeysRoomFloor && roomLeft() is { } left && left < CloudFolderFormat.RoomFloor;
    SetControl("roomLow", roomLow ? "1" : null);
    _ = DaySent(t);
    unsentBytes = Profile.UnsentCapBytes is null ? 0 : engine.UnsentBytes();
    SetControl("recordDiskLow", null);
    var today = t / CloudFolderFormat.Day;
    var busyFiles = 0;
    // Paced (project folders): at most `BytesPerLook` recorded per look; the rest goes in the next looks.
    long recordedBytes = 0;
    int rereadFiles = 0; long rereadBytes = 0;
    foreach (var path in walk.Files.Keys.OrderBy(p => p, StringComparer.Ordinal))
    {
      if (Profile.BytesPerLook is { } pace && recordedBytes >= pace) { dirty = true; break; }
      var entry = walk.Files[path];
      var mark = DeleteState().Mark(path);
      if (mark?.Mark == CloudLocalMark.OnlyOnThisPc) continue;
      if (mark is not null)
      {
        // A file back at a marked place: one path's error never stops the look (the mark stays; tried again).
        try { _ = Settle(path, engine); } catch (CloudFailure e) { Report(e); }
        continue;
      }
      var silent = false;
      if (Base(path) is { } known && known.Bytes == entry.Bytes && known.Modified == entry.Modified)
      {
        if (!HasSilentEdit(path, entry, known, ref rereadFiles, ref rereadBytes)) continue;
        silent = true;
      }
      var seen = state.Seen.GetValueOrDefault(path);
      if (seen is null || seen.Bytes != entry.Bytes || seen.Modified != entry.Modified)
      {
        if (seen is null) state.Seen[path] = seen = new SeenRow();
        seen.Bytes = entry.Bytes; seen.Modified = entry.Modified; seen.ChangedAt = t;
        if (!hurry && !silent) continue;
      }
      else if (t - seen.ChangedAt < CloudFolderFormat.Quiet && !hurry && !silent) continue;
      // A file back at a place whose "Cloud" choice a look cleared is checked once it is still, BEFORE the send limits.
      try { if (CloudChoiceStands(path, null, engine)) continue; }
      catch (CloudFailure e) { Report(e); continue; }
      long sentAt = seen.SentAt; var streak = seen.Streak;
      var gap = streak >= CloudFolderFormat.BusyStreak ? CloudFolderFormat.BusyLongGap : streak >= 1 ? CloudFolderFormat.BusyGap : 0;
      if (!hurry && sentAt > 0 && t - sentAt < gap) continue;
      // Past 1 GB, new and changed files stay here (nothing is removed; one line says so).
      if (full) continue;
      // At most 6 versions of one file a day; then it waits until it has been still an hour.
      var versionsToday = state.DayCount.TryGetValue(path, out var day) && day.Day == today ? day.Count : 0;
      if (versionsToday >= CloudFolderFormat.VersionsPerDay && t - seen.ChangedAt < CloudFolderFormat.StillAfterLimit) { busyFiles++; continue; }
      // Held by the kind's floor or cap: the walk stops here, by the size it already knows, before any file is read
      // (a held look must not read and fingerprint every waiting file each time).
      if (RecordHeld(entry.Bytes)) break;
      bool recorded;
      // A path that is a file on one side and a folder on the other is skipped here, never the look.
      try { recorded = Settle(path, engine); } catch (CloudFailure e) when (e.Code is "unsafe_configuration" or "version_changed") { continue; }
      if (recorded)
      {
        recordedBytes += entry.Bytes;
        state.DayCount[path] = day is not null && day.Day == today ? new DayRow { Day = today, Count = day.Count + 1 } : new DayRow { Day = today, Count = 1 };
        // A file that keeps changing: each send within 10 minutes of the last one lengthens the gap.
        var next = sentAt > 0 && t - sentAt < CloudFolderFormat.BusyLongGap ? streak + 1 : 1;
        seen.SentAt = t; seen.Streak = next;
      }
    }
    SetControl("busyFiles", busyFiles > 0 ? busyFiles.ToString(CultureInfo.InvariantCulture) : null);
    foreach (var stale in state.DayCount.Where(d => d.Value.Day < today).Select(d => d.Key).ToArray()) state.DayCount.Remove(stale);
    // Rows of files that stayed still for an hour are dropped (the gap starts afresh).
    foreach (var still in state.Seen.Where(s => s.Value.ChangedAt < t - 3_600_000 && s.Value.SentAt < t - 3_600_000).Select(s => s.Key).ToArray()) state.Seen.Remove(still);
    // "Only on this PC" lives only where this PC has the file: a kept file he later removed by hand leaves no mark.
    foreach (var m in DeleteState().Marks().Where(m => m.Mark == CloudLocalMark.OnlyOnThisPc && !walk.Files.ContainsKey(m.Place) && !walk.ExcludedPaths.Contains(m.Place)))
      if (ReadLocal(m.Place).Kind == CloudFolderDisk.Kind.Absent)
      {
        DeleteState().ClearMark(m.Place);
        Book.Cleared.Add(m.Place);
      }
    await Removals(walk, engine, t);
    CompareCopy(engine);
    PlaceArrivals(engine);
    more = engine.LastSeq > engine.Cursor;
    if (engine.LastSeq != journalBefore) Changed?.Invoke();
  }

  // ---- Cost ----

  private bool HasSilentEdit(string path, CloudFolderWalk.Entry entry, BaseRow known, ref int files, ref long bytes)
  {
    if (entry.Changed <= 0 || entry.Changed == known.Changed) return false;
    if (files >= 300 || bytes >= 64_000_000) { dirty = true; return false; }
    if (!hurry && DateTime.UtcNow.Ticks - entry.Changed < CloudFolderFormat.Quiet * TimeSpan.TicksPerMillisecond)
    { dirty = true; return false; }
    var content = InspectLocal(path);
    if (content is null || filesAt.StampOf(path) is not { } after || after.Bytes != entry.Bytes || after.Modified != entry.Modified || after.Changed != entry.Changed) return false;
    files++; bytes += entry.Bytes;
    if (content.Hash != known.Hash) return true;
    // Rights or a second hard name can change the stamp without changing a byte. Check it only once.
    known.Changed = entry.Changed;
    return false;
  }

  private void NotePresence(CloudFolderWalk walk, long at)
  {
    foreach (var (path, entry) in walk.Files)
    {
      var same = lastObservedFiles is not null ? lastObservedFiles.TryGetValue(path, out var seen) && seen == entry
        : Base(path) is { } agreed && agreed.Bytes == entry.Bytes && agreed.Modified == entry.Modified;
      if (!same || !state.Presence.ContainsKey(path)) state.Presence[path] = at;
    }
    // The most recent look remains in memory while files stay still. Persist it when one actually disappears, so
    // the witness sees a narrow two-look window rather than an old AI write from much earlier in the run.
    if (lastObservedFiles is not null)
      foreach (var path in lastObservedFiles.Keys.Where(p => !walk.Files.ContainsKey(p) && !walk.ExcludedPaths.Contains(p))) state.Presence[path] = lastObservedAt;
    lastObservedFiles = walk.Files;
    lastObservedAt = at;
  }

  /// What this PC sent of this kind today (bytes). A new day starts at 0.
  private long DaySent(long t)
  {
    var today = (t / CloudFolderFormat.Day).ToString(CultureInfo.InvariantCulture);
    if (Control("day") != today)
    {
      SetControl("day", today); SetControl("daySent", "0"); SetControl("dayFull", null);
      if (dayBudget is null) return 0;
    }
    if (dayBudget is not null) return dayBudget.Sent(t / CloudFolderFormat.Day);
    return long.TryParse(Control("daySent"), NumberStyles.None, CultureInfo.InvariantCulture, out var sent) ? sent : 0;
  }
  /// May `bytes` more be recorded (and so sent) now? No while the account's room is low or today's budget would pass
  /// 200 MB (then one line says so). Sync now does not pass it.
  private bool MayRecord(long bytes)
  {
    if (roomLow || RecordHeld(bytes)) return false;
    if (Profile.DailySendBytes is not { } cap) return true;
    if (DaySent(now()) + bytes > cap) { SetControl("dayFull", "1"); return false; }
    return true;
  }
  /// True while the kind's floor or cap holds back `bytes` more. The copy and the engine's retained bytes each take the
  /// file's size again, so under the floor it waits (one line says so); and it is never more than the cap ahead of the
  /// upload (one file larger than the cap still goes once the queue is empty).
  private bool RecordHeld(long bytes)
  {
    if (Profile.RecordFloorBytes is { } floor && (AvailableDisk() < floor || bytes > (AvailableDisk() - floor) / 2))
    { SetControl("recordDiskLow", "1"); return true; }
    return Profile.UnsentCapBytes is { } ahead && unsentBytes > 0 && unsentBytes + bytes > ahead;
  }
  private void Spent(long bytes)
  {
    unsentBytes += bytes;
    diskReserved = bytes > (long.MaxValue - diskReserved) / 2 ? long.MaxValue : diskReserved + 2 * bytes;
    if (dayBudget is not null) { _ = DaySent(now()); dayBudget.Add(bytes, now() / CloudFolderFormat.Day); return; }
    SetControl("daySent", (DaySent(now()) + bytes).ToString(CultureInfo.InvariantCulture));
  }
  /// Below 2 GB free: nothing that arrives is written or kept (one line). True while it is low.
  private bool CheckDisk()
  {
    var low = AvailableDisk() < CloudFolderFormat.DiskFloor;
    SetControl("diskLow", low ? "1" : null);
    return low;
  }
  private long AvailableDisk()
  {
    if (!diskRead) { diskAtStart = freeDisk() ?? long.MaxValue; diskRead = true; }
    return diskReserved >= diskAtStart ? 0 : diskAtStart - diskReserved;
  }

  /// A place whose "Only on this PC" mark a look cleared (the file was gone). Bytes this place held before get the mark
  /// back and are never uploaded (true); bytes never seen here are his new file (false, the memory goes).
  private bool CloudChoiceStands(string path, string? localHash, CloudFolderEngine engine)
  {
    if (!Book.Cleared.Contains(path) || DeleteState().Mark(path) is not null) return false;
    if (localHash is null)
    {
      if (Profile.Refusal(path) is not null || filesAt.CaseClash(path) || filesAt.StampOf(path) is not { } before) return false;
      var read = ReadLocal(path);
      if (!read.IsFile || filesAt.StampOf(path) != before || read.Bytes!.LongLength != before.Bytes) return false;
      localHash = Hash(read.Bytes!);
    }
    if (engine.KnownVersion(path, localHash))
    {
      DeleteState().PutMark(new CloudDeleteMark(path, CloudLocalMark.OnlyOnThisPc, now()));
      Book.Cleared.Remove(path);
      return true;
    }
    Book.Cleared.Remove(path);
    return false;
  }

  /// One path, folder to copy. True when the copy changed (the engine is told by the reconcile that follows).
  private bool Settle(string path, CloudFolderEngine engine)
  {
    // Its size and time are read before AND after its bytes; a file still being written waits. A name that differs
    // only by capitals from the file on disk is not that file.
    if (Permission(path) is not { } permission || filesAt.CaseClash(path) || filesAt.StampOf(path) is not { } before) return false;
    if (DeleteState().Mark(path) is null && Base(path) is { } agreed && agreed.Bytes == before.Bytes && agreed.Modified == before.Modified
      && agreed.Changed == before.Changed) return false;
    AlignLocalSpelling(path, engine, permission);
    if (before.Bytes > CloudFolderDisk.InMemoryBytes || CloudFolderDisk.StampOf(CopyRoot, path)?.Bytes > CloudFolderDisk.InMemoryBytes)
      return SettleStream(path, engine, permission);
    var read = ReadLocal(path);
    if (!read.IsFile) return false;
    var local = read.Bytes!;
    AfterReadForTests?.Invoke(path);
    if (!permission.IsCurrent) return false;
    if (filesAt.StampOf(path) != before || local.LongLength != before.Bytes || local.LongLength > Profile.MaximumFileBytes) return false;
    var localHash = Hash(local);
    // His "Cloud" choice survives a branch switch: bytes this place held before come back as "Only on this PC".
    if (CloudChoiceStands(path, localHash, engine)) return false;
    if (DeleteState().Mark(path) is { } mark)
    {
      if (mark.Mark == CloudLocalMark.OnlyOnThisPc) return false;
      // J-7: an old checkout must never publish a rollback over a newer Cloud version. The mark is cleared only AFTER
      // the check and its write succeeded; an error in between leaves it, so the next look decides again.
      if (WasCloudVersion(path, localHash, engine) && CloudFolderDisk.Read(CopyRoot, path) is { IsFile: true } newest)
      {
        var hash = Hash(newest.Bytes!);
        if (hash != localHash)
        {
          if (!EnsureSafetyCopy()) return false;
          KeepMine(path, now(), local, now());
          CrashPointForTests?.Invoke("j7:beforeWrite");
          WriteLocal(path, newest.Bytes!, localHash);
        }
        SetBase(path, hash, newest.Bytes!.LongLength, filesAt.Modified(path) ?? now());
        DeleteState().ClearMark(path);
        return false;
      }
      // Unknown bytes are the person's new version ON TOP of the latest Cloud head, regardless of file dates.
      if (!MayRecord(local.LongLength)) return false;
      string? expecting = null;
      if (CloudFolderDisk.Read(CopyRoot, path) is { IsFile: true } held)
      {
        expecting = Hash(held.Bytes!);
        KeepVersion(ItemKey(path), Name(path), Place(path), now(), DeviceId, held.Bytes!, now());
      }
      WriteCopy(path, local, expecting);
      Spent(local.LongLength);
      SetBase(path, localHash, local.LongLength, filesAt.Modified(path) ?? now());
      DeleteState().ClearMark(path);
      return true;
    }
    var modified = filesAt.Modified(path) ?? before.Modified;
    var known = Base(path);
    var copy = CloudFolderDisk.Read(CopyRoot, path);
    if (copy.Kind == CloudFolderDisk.Kind.Blocked) return false;
    var copyHash = copy.IsFile ? Hash(copy.Bytes!) : null;
    if (localHash == known?.Hash || localHash == copyHash)
    {
      // Only its time changed, or the copy already holds these bytes: nothing to send.
      SetBase(path, localHash, local.LongLength, modified);
      return false;
    }
    if (copyHash is null || copyHash == known?.Hash)
    {
      if (!MayRecord(local.LongLength)) return false;
      var copyAt = CloudFolderDisk.Modified(CopyRoot, path) ?? modified;
      WriteCopy(path, local, copyHash);
      Spent(local.LongLength);
      CloudFolderDisk.SetModified(CopyRoot, path, known?.Bytes == local.LongLength && known.Modified == modified ? Math.Max(modified, copyAt) + 2 : modified);
      SetBase(path, localHash, local.LongLength, modified);
      state.Gone.Remove(path);
      // A file back at a place that was in the Bin is in use again (on the other devices too, when it arrives).
      if (copyHash is null) TakeFromBin(ItemKey(path), now());
      return true;
    }
    // Both changed: the copy holds a version from another device not written here yet, the folder an edit not sent yet.
    return BothChanged(path, local, localHash, modified, engine);
  }

  /// The one rule for one path whose folder file and copy both changed since they last agreed. True when the copy changed.
  private bool BothChanged(string path, byte[] local, string localHash, long modified, CloudFolderEngine engine)
  {
    if (CloudFolderDisk.Read(CopyRoot, path) is not { IsFile: true } copy) return false;
    var copyBytes = copy.Bytes!;
    var copyHash = Hash(copyBytes);
    if (engine.CurrentVersion(path) is not { } arrived || arrived.RawHash != copyHash) return false;
    var agreedAt = engine.LatestTime(path, arrived.Parents);
    var t = now();
    var localAt = CloudBootFilesFormat.Clamp(modified, agreedAt, t);
    var fairTimes = filesAt.IsMany || startedFresh;
    var pick = CloudBootFilesFormat.Newest(new(localAt, DeviceId, !fairTimes && Base(path) is null),
      new(arrived.CreatedAt, arrived.OriginDevice, !fairTimes && arrived.Parents.Count == 0), t);
    var item = ItemKey(path);
    if (pick == CloudBootFilesNewest.Local)
    {
      // His edit here is newer: it is recorded BESIDE the arrived version (same parents). The arrived one is kept 30 days.
      if (!MayRecord(local.LongLength)) return false;
      KeepVersion(item, Name(path), Place(path), arrived.CreatedAt, arrived.OriginDevice, copyBytes, t);
      engine.SetNextParents(path, arrived.Parents);
      WriteCopy(path, local, copyHash);
      Spent(local.LongLength);
      CloudFolderDisk.SetModified(CopyRoot, path, modified);
      SetBase(path, localHash, local.LongLength, modified);
      return true;
    }
    // The arrived version is newer: his edit is kept 30 days (a version he can open), then the newer one is written.
    if (!EnsureSafetyCopy()) return false;
    var until = KeepMine(path, localAt, local, t);
    WriteLocal(path, copyBytes, localHash);
    SetLocalModified(path, arrived.CreatedAt);
    SetBase(path, copyHash, copyBytes.LongLength, filesAt.Modified(path) ?? arrived.CreatedAt);
    state.Lines[path] = new LineRow { Device = arrived.OriginDevice, KeptUntil = until, At = t };
    return false;
  }

  /// Two reliable looks at a nonempty root. An unknown witness is by hand and never travels.
  /// With many project roots, judge each missing path on disk: an unreadable item holds back only itself.
  private async Task Removals(CloudFolderWalk walk, CloudFolderEngine engine, long t)
  {
    if (!walk.Present || (!walk.Reliable && !filesAt.IsMany) || walk.Files.Count == 0) return;
    foreach (var (path, row) in state.Base.ToArray())
    {
      if (walk.Files.ContainsKey(path) || walk.ExcludedPaths.Contains(path)) { state.Gone.Remove(path); continue; }
      if (walk.NotWalked.Contains(path.Split('/')[0])) continue;
      if (DeleteState().Mark(path) is not null) continue;
      if (ReadLocal(path).Kind != CloudFolderDisk.Kind.Absent)
      {
        // A later disappearance must have its own two absent looks after an unreadable/present item.
        state.Gone.Remove(path);
        continue;
      }
      if (!state.Gone.TryGetValue(path, out var since)) { state.Gone[path] = t; continue; }
      if (t - since < CloudFolderFormat.Quiet) continue;
      // Only the witness decides here, never an intent left in the table.
      var lastSeen = Math.Min(state.Presence.TryGetValue(path, out var at) ? at : row.Modified, since);
      var permission = Permission(path);
      if (permission is null) continue;
      var answer = await witness.WhoAsync(filesAt.Full(path) ?? CloudFolderDisk.Full(Folder, path), DateTimeOffset.FromUnixTimeMilliseconds(lastSeen), DateTimeOffset.FromUnixTimeMilliseconds(since));
      if (!permission.IsCurrent) continue;
      var travelled = false;
      if (answer.Kind == CloudDeleteWitnessAnswer.Kinds.Ai && answer.Session is { } session && answer.Group is { } group
        && CopyFingerprint(path) == row.Hash)
      {
        var intent = new CloudDeleteIntent(path, CloudDeleteScope.Everywhere, CloudDeleteBy.Ai, DeviceId, session, answer.Agent, t, group);
        try { RemoveItem(path, intent, engine, wasHere: false); travelled = true; }
        catch (Exception e) when (e is CloudFailure or CloudDeleteRuleException) { Report(e); }
      }
      // By hand, or a newer Cloud edit arrived while the file was absent, or the AI's removal could not be recorded.
      if (!travelled) DeleteState().PutMark(new CloudDeleteMark(path, CloudLocalMark.NotOnThisPc, t));
      state.Gone.Remove(path);
    }
  }

  // ---- Copy -> folder (what arrived from his other devices) ----

  /// Every path an arrival touched whose copy holds bytes the folder has not agreed on yet is placed by the rules. A path
  /// that could not be placed now stays listed. Nothing is written while the folder is missing or the disk is low.
  private void PlaceArrivals(CloudFolderEngine engine)
  {
    if (state.Arrived.Count == 0 && Control("clashNames") is null) return;
    if (RootUnavailable())
    {
      foreach (var path in state.Arrived) NotePlacementWait(path, "the project folder cannot be written on this PC now");
      return;
    }
    if (CheckDisk()) return;
    var clashes = new List<string>();
    var byPath = state.ArrivalVersions.GroupBy(v => v.Value.Path).ToDictionary(g => g.Key, g => g.ToArray(), StringComparer.Ordinal);
    foreach (var path in state.Arrived.Where(p => DeleteState().Mark(p)?.Mark == CloudLocalMark.NotOnThisPc).ToArray())
      if (!byPath.TryGetValue(path, out var waiting) || engine.CurrentVersion(path) is { } current
        && waiting.Any(v => engine.RetainedPart(v.Key)?.Version == current.Version)) DropArrival(path);
    // A settled local-only path has no arriving authority. It never consumes a placement slot. Genuine blocked
    // versions stay queued, but a rotating cursor makes them yield to the rest of the queue on the next look.
    var eligible = state.Arrived.Where(p => DeleteState().Mark(p)?.Mark != CloudLocalMark.OnlyOnThisPc || byPath.ContainsKey(p))
      .OrderBy(p => p, StringComparer.Ordinal).ToArray();
    var batch = lastPlacementPath is null ? eligible.Take(2000).ToArray()
      : eligible.Where(p => string.CompareOrdinal(p, lastPlacementPath) > 0)
        .Concat(eligible.Where(p => string.CompareOrdinal(p, lastPlacementPath) <= 0)).Take(2000).ToArray();
    foreach (var path in batch)
    {
      lastPlacementPath = path;
      if (Permission(path) is null) { NotePlacementWait(path, "the project folder cannot be written on this PC now"); continue; }
      var versions = byPath.GetValueOrDefault(path) ?? [];
      var deferredClash = false;
      foreach (var (identity, row) in versions)
      {
        if (engine.RetainedPart(identity) is not { } part) { NotePlacementWait(path, "the record of its newest version is missing"); deferredClash = true; continue; }
        if (row.CaseClash)
        {
          try
          {
            if (KeptBesideByCapitals(part, engine)) state.ArrivalVersions.Remove(identity);
            else { NotePlacementWait(path, "its newest version cannot be placed yet"); deferredClash = true; }
          }
          catch (CloudFailure) { NotePlacementWait(path, "its newest version cannot be placed yet"); deferredClash = true; }
          continue;
        }
        try { engine.ProjectRetained(part, Projection, ProjectionSize); KeptBeside(part, engine); }
        catch (CloudFailure) { NotePlacementWait(path, "the content of its newest version cannot be read or placed yet"); deferredClash = true; }
      }
      if (deferredClash) continue;
      if (versions.Length > 0 && versions.All(v => v.Value.CaseClash)) { DropArrival(path); continue; }
      var mark = DeleteState().Mark(path)?.Mark;
      if (mark == CloudLocalMark.NotOnThisPc) { DropArrival(path); continue; }
      if (Profile.Refusal(path) is not null) { DropArrival(path); continue; }
      if (CloudFolderDisk.StampOf(CopyRoot, path)?.Bytes > CloudFolderDisk.InMemoryBytes || filesAt.StampOf(path)?.Bytes > CloudFolderDisk.InMemoryBytes)
      {
        try
        {
          var authority = mark != CloudLocalMark.OnlyOnThisPc || engine.CurrentVersion(path) is { } head && versions.Any(v => engine.RetainedPart(v.Key)?.Version == head.Version);
          if (authority && ArriveStream(path, engine, mark == CloudLocalMark.OnlyOnThisPc)) DropArrival(path);
        }
        catch (CloudFailure error) { Report(error); }
        continue;
      }
      if (filesAt.CaseClash(path) || CloudFolderDisk.Read(CopyRoot, path) is not { IsFile: true } copy)
      {
        NotePlacementWait(path, "the content of its newest version cannot be read or placed yet");
        continue;
      }
      // A name that is a folder here and a file there (or the other way) stays apart, named.
      if (filesAt.FileFolderClash(path)) { clashes.Add(Name(path)); continue; }
      var copyHash = Hash(copy.Bytes!);
      if (mark == CloudLocalMark.OnlyOnThisPc)
      {
        // Only a newly arrived version that owns the copy can reunite this path. Keep the mark through every block.
        if (engine.CurrentVersion(path) is not { } current || !versions.Any(v => engine.RetainedPart(v.Key)?.Version == current.Version)) continue;
        var local = ReadLocal(path);
        if (local.Kind == CloudFolderDisk.Kind.Blocked) continue;
        try
        {
          var hash = local.IsFile ? Hash(local.Bytes!) : null;
          if (hash != copyHash)
          {
            if (!EnsureSafetyCopy()) continue;
            if (local.IsFile) KeepMine(path, now(), local.Bytes!, now());
            WriteLocal(path, copy.Bytes!, hash);
          }
          if (ReadLocal(path) is not { IsFile: true } written || Hash(written.Bytes!) != copyHash) continue;
          SetLocalModified(path, current.CreatedAt);
          SetBase(path, copyHash, copy.Bytes!.LongLength, filesAt.Modified(path) ?? current.CreatedAt);
          DeleteState().ClearMark(path);
          TakeFromBin(ItemKey(path), now());
        }
        catch (CloudFailure) { continue; }
      }
      if (copyHash != Base(path)?.Hash)
      {
        try { Arrive(path, copy.Bytes!, copyHash, Base(path), engine); }
        catch (CloudFailure) { continue; }
      }
      // Placed (or his newer edit is now the copy's): done. Otherwise it waits for the next look.
      if (CloudFolderDisk.Read(CopyRoot, path) is { IsFile: true } held && Hash(held.Bytes!) == Base(path)?.Hash) DropArrival(path);
    }
    SetControl("clashNames", clashes.Count == 0 ? null : string.Join("\n", clashes));
  }

  private void DropArrival(string path)
  {
    if (placementWaits.Remove(path)) log(Profile.Label + ": a waiting file is in step again");
    state.Arrived.Remove(path);
    foreach (var identity in state.ArrivalVersions.Where(v => v.Value.Path == path).Select(v => v.Key).ToArray()) state.ArrivalVersions.Remove(identity);
  }
  private void NotePlacementWait(string path, string reason)
  {
    if (placementWaits.ContainsKey(path)) return;
    placementWaits[path] = reason;
    log(Profile.Label + ": a file keeps waiting because " + reason + "; it is tried again at the next look");
  }

  private void Arrive(string path, byte[] copyBytes, string copyHash, BaseRow? known, CloudFolderEngine engine)
  {
    var t = now();
    var found = ReadLocal(path);
    switch (found.Kind)
    {
      case CloudFolderDisk.Kind.Blocked:
        return;
      case CloudFolderDisk.Kind.Absent:
        // A previously agreed file disappeared here: the two-look witness decides before any placement.
        if (known is not null) return;
        WriteLocal(path, copyBytes, null);
        if (engine.CurrentVersion(path)?.CreatedAt is { } at) SetLocalModified(path, at);
        SetBase(path, copyHash, copyBytes.LongLength, filesAt.Modified(path) ?? t);
        state.Gone.Remove(path);
        TakeFromBin(ItemKey(path), t);
        return;
      default:
        var local = found.Bytes!;
        var localHash = Hash(local);
        if (localHash == copyHash) { SetBase(path, copyHash, local.LongLength, filesAt.Modified(path) ?? t); return; }
        if (known is not null && localHash == known.Hash && (!filesAt.IsMany || engine.CurrentVersion(path) is { } incoming
          && engine.DescendsFromBytes(path, incoming.Parents, localHash)))
        {
          // His file is the version both agreed on: the newer one replaces it; his is kept 30 days (a way back).
          if (!EnsureSafetyCopy()) return;
          // Bytes that never arrived from another device are HIS: kept under his own key for their full 30 days.
          if (engine.ArrivedVersion(path, localHash) is null) KeepMine(path, known.Modified, local, t);
          else KeepVersion(ItemKey(path), Name(path), Place(path), known.Modified, DeviceId, local, t);
          WriteLocal(path, copyBytes, localHash);
          if (engine.CurrentVersion(path)?.CreatedAt is { } made) SetLocalModified(path, made);
          SetBase(path, copyHash, copyBytes.LongLength, filesAt.Modified(path) ?? t);
          return;
        }
        // Both changed (or a file of the same name was here before he joined: rule J, his first copy loses and is kept).
        var modified = filesAt.Modified(path) ?? t;
        if (BothChanged(path, local, localHash, modified, engine)) CompareCopy(engine, [path]);
        return;
    }
  }

  // ---- The Bin, versions, the lines ----

  public Task<string?> WaitingLineAsync() => Task.FromResult<string?>(Control("folderMissing") == "1" ? Profile.Words.FolderMissing : null);
  public CloudFolderAnswer? WaitingAnswer() => Control("folderMissing") == "1" ? new CloudFolderAnswer(true) : null;

  /// Explicit root recreation, never performed by sync. Restores Cloud bytes only on this person's press.
  public async Task MakeFolderAgainAsync()
  {
    await Enter();
    try
    {
      var engine = Core();
      FinishArrivedRemovals(engine);
      // Project folders are the person's own folders: never made here (a project not on this PC waits).
      if (filesAt.IsMany) return;
      Directory.CreateDirectory(Folder);
      SetControl("folderMissing", null);
      foreach (var path in state.Base.Keys) state.Arrived.Add(path);
      foreach (var path in state.Arrived.ToArray())
      {
        if (DeleteState().Mark(path) is not null || ReadLocal(path).Kind != CloudFolderDisk.Kind.Absent
          || CloudFolderDisk.Read(CopyRoot, path) is not { IsFile: true } copy) continue;
        WriteLocal(path, copy.Bytes!, null);
        SetBase(path, copy.Bytes!, now());
      }
      RetryRemovalHeads(engine);
    }
    finally { Save(); Leave(); }
  }

  public IReadOnlyList<CloudFolderKept> Bin() =>
    keeper.List(Profile.KeeperKind).Select(b => new CloudFolderKept(b.Path, b.Name, b.Place, b.RemovedAt, b.Device, b.Bytes, b.KeptUntil, b.Sha256))
      .Concat(state.StreamVersions.Where(v => v.Binned).Select(v => v.Value)).ToArray();
  /// Every version kept of one file, newest first: the one kept arrival or replaced version, and ALL of his own losing
  /// edits (and files Put back displaced), each for its 30 days.
  public IReadOnlyList<CloudFolderKept> Versions(string path) =>
    keeper.Versions(ItemKey(path)).Concat(keeper.Versions(MineKey(path))).OrderByDescending(k => k.At).ThenBy(k => k.Sha256, StringComparer.Ordinal)
      .Select(k => new CloudFolderKept(path, k.Name, k.Place, k.At, k.Device, k.Bytes, k.KeptUntil, k.Sha256))
      .Concat(state.StreamVersions.Where(v => v.Path == path && !v.Binned).Select(v => v.Value)).OrderByDescending(v => v.At).ToArray();
  /// A kept version or Bin item as a file he can open (a copy in the app's own folder, named after the file).
  public string? Openable(string path, string sha256)
  {
    if (state.StreamVersions.Any(v => v.Path == path && v.Hash == sha256)) return OpenStream(path, sha256);
    if (keeper.Content(Profile.KeeperKind, sha256) is not { } bytes) return null;
    var target = Path.Combine(StateRoot, "opened", sha256[..12], Name(path));
    try
    {
      if (!File.Exists(target) || !File.ReadAllBytes(target).AsSpan().SequenceEqual(bytes)) new CloudFileSlot(target).Write(bytes);
    }
    catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return null; }
    return target;
  }
  /// Put back from the Bin: the file is written where it was (a different file there now is kept as a version first)
  /// and the next look sends it, on top of the removal, so it comes back on his other devices too.
  public async Task<bool> PutBackAsync(string path)
  {
    await Enter();
    try
    {
      var item = ItemKey(path);
      var t = now();
      if (state.StreamVersions.Any(v => v.Path == path && v.Binned)) return PutBackStream(path);
      if (keeper.Get(item) is not { } binned || keeper.Content(Profile.KeeperKind, binned.Sha256) is not { } bytes || !FolderPresent()) return false;
      var there = ReadLocal(path);
      switch (there.Kind)
      {
        case CloudFolderDisk.Kind.Blocked: return false;
        case CloudFolderDisk.Kind.Absent: WriteLocal(path, bytes, null); break;
        default:
          var hash = Hash(there.Bytes!);
          if (hash != binned.Sha256)
          {
            // The file Put back displaces is his: kept under its own key for its full 30 days.
            KeepMine(path, t, there.Bytes!, t);
            WriteLocal(path, bytes, hash);
          }
          break;
      }
      DeleteState().ClearMark(path);
      TakeFromBin(item, t);
      dirty = true;
      return true;
    }
    finally { Save(); Leave(); }
  }
  /// One line per replaced file, newest first.
  public IReadOnlyList<CloudFolderReplacedLine> ReplacedLines(IReadOnlyDictionary<string, string> names)
  {
    var t = now();
    return state.Lines.Where(l => l.Value.KeptUntil > t).OrderByDescending(l => l.Value.At)
      .Select(l => new CloudFolderReplacedLine(names.GetValueOrDefault(l.Value.Device.ToLowerInvariant()) ?? CloudDeleteWords.AnotherDevice, Name(l.Key), Place(l.Key),
        l.Value.KeptUntil, ItemKey(l.Key))).ToArray();
  }
  /// Every file the Cloud page counts, by its path relative to the folder (read only; the AI tools' targets).
  public IReadOnlyList<string> TrackedPaths() => state.Base.Keys.OrderBy(p => p, StringComparer.Ordinal).ToArray();
  /// The Cloud page's numbers: files that travel, and their size (what this PC and the Cloud agree on).
  public (int Files, long Bytes) Counts() => (state.Base.Count, state.Base.Values.Sum(b => b.Bytes));

  /// The daily sweep: kept versions and Bin items older than 30 days, opened copies, safety copies after 30 days, and
  /// the engine's retained copies nothing needs. Only on the service clock: a PC clock that is ahead must never empty the
  /// Bin. False when it did not run.
  public async Task<bool> SweepDailyAsync()
  {
    await Enter();
    try
    {
      if (serviceNow() is null) return false;
      var t = now();
      keeper.Sweep(t);
      SweepStreams(t);
      foreach (var gone in state.Lines.Where(l => l.Value.KeptUntil <= t).Select(l => l.Key).ToArray()) state.Lines.Remove(gone);
      try { Directory.Delete(Path.Combine(StateRoot, "opened"), recursive: true); } catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
      SweepSafetyCopies(t);
      Core().SweepRetained(state.ArrivalVersions.Keys);
      return true;
    }
    finally { Save(); Leave(); }
  }
  private void SweepSafetyCopies(long t)
  {
    var folder = Path.Combine(StateRoot, "safety");
    if (!Directory.Exists(folder)) return;
    foreach (var made in Directory.EnumerateDirectories(folder))
    {
      var name = Path.GetFileName(made);
      if (name.StartsWith('.') || !DateTime.TryParseExact(name, "yyyyMMdd-HHmmss", CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal | DateTimeStyles.AdjustToUniversal, out var at)) continue;
      if (t - CloudFolderDisk.Ms(at) <= CloudFolderFormat.SafetyKeptFor) continue;
      try { Directory.Delete(made, recursive: true); } catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
      if (Control("safetyCopy") == made) SetControl("safetyCopy", null);
    }
  }
  /// Every losing version stays openable for its full retention period, including after further conflicts.
  private long KeepVersion(string itemKey, string name, string? place, long at, string device, byte[] content, long t)
  {
    var until = keeper.Keep(Profile.KeeperKind, itemKey, name, place, at, device, content, t);
    return until;
  }
  /// His own work that sync set aside: kept under its own key (`<item>|mine`), only the 30-day sweep removes it.
  private long KeepMine(string path, long at, byte[] content, long t) => keeper.Keep(Profile.KeeperKind, MineKey(path), Name(path), Place(path), at, DeviceId, content, t);
  private void KeepBinnedHistory(string path, string? replacingWith = null)
  {
    if (keeper.Get(ItemKey(path)) is not { } old || old.Sha256 == replacingWith || keeper.Content(Profile.KeeperKind, old.Sha256) is not { } bytes) return;
    keeper.Keep(Profile.KeeperKind, MineKey(path), old.Name, old.Place, old.RemovedAt, old.Device, bytes, now());
  }
  private void TakeFromBin(string itemKey, long t)
  {
    TakeStreamBin(itemKey[(Profile.KeeperKind.Length + 1)..], t);
    KeepBinnedHistory(itemKey[(Profile.KeeperKind.Length + 1)..]);
    keeper.Take(itemKey, t);
  }

  /// The Cloud page's lines for this kind, one per thing that holds files back or keeps them apart. Empty when nothing does.
  public IReadOnlyList<string> PageLines()
  {
    IReadOnlyList<string> Names(string key) => Control(key) is { } v ? v.Split('\n') : [];
    var lines = new List<string>();
    if (Control("folderMissing") == "1") lines.Add(Profile.KeeperKind == CloudFileKind.CloudFolder.KeeperKind ? "Your Cloud folder is not on this PC"
      : filesAt.IsMany ? "No project's folder is on this PC" : "Your artifacts folder is not on this PC");
    var words = Profile.Words;
    if (Names("gateWaiting") is { Count: > 0 } waiting) lines.Add(words.Gate(waiting));
    if (Control("roomLow") == "1") lines.Add(words.RoomLow);
    if (Control("folderFull") == "1") lines.Add(words.Full);
    if (Control("dayFull") == "1" && Control("day") == (now() / CloudFolderFormat.Day).ToString(CultureInfo.InvariantCulture)) lines.Add(words.DayFull);
    if (int.TryParse(Control("busyFiles"), out var busyCount) && busyCount > 0) lines.Add(words.Busy(busyCount));
    if (Control("diskLow") == "1") lines.Add(words.DiskLow);
    if (Control("recordDiskLow") == "1") lines.Add(RecordDiskLowLine);
    if (int.TryParse(Control("tooLarge"), out var largeCount) && largeCount > 0) lines.Add(words.TooLarge(largeCount));
    if (Names("secretNames") is { Count: > 0 } secret) lines.Add(words.Secret(secret));
    if (Names("spellingNames") is { Count: > 0 } spelling) lines.Add(words.Spelling(spelling));
    if (Names("clashNames") is { Count: > 0 } clash) lines.Add(words.Clash(clash));
    return lines;
  }
  /// What waits (said plainly) and what is left out on purpose (named).
  public (int Items, long Bytes, IReadOnlyList<string> Gaps, IReadOnlyList<string> Exclusions) Coverage()
  {
    var counted = Counts();
    var large = int.TryParse(Control("tooLarge"), out var l) ? l : 0;
    var gaps = PageLines().Where(line => large == 0 || line != Profile.Words.TooLarge(large)).ToArray();
    var exclusions = Profile.Words.Exclusions.ToList();
    if (large > 0) exclusions.Add(Profile.Words.TooLarge(large));
    return (counted.Files, counted.Bytes, gaps, exclusions);
  }

  // ---- The safety copy ----

  /// Before the FIRST change that replaces or removes a file in his folder on this PC: a copy of every file that travels,
  /// in the app's own folder (`<state>\safety\<date>`). Kept 30 days. A copy that cannot be made stops every replace and
  /// removal (one log line; tried again at the next look); new files still arrive.
  private bool EnsureSafetyCopy()
  {
    if (Control("safetyCopy") is { } made && Directory.Exists(made)) return true;
    var folder = Path.Combine(StateRoot, "safety");
    var target = Path.Combine(folder, DateTimeOffset.FromUnixTimeMilliseconds(now()).UtcDateTime.ToString("yyyyMMdd-HHmmss", CultureInfo.InvariantCulture));
    var staging = Path.Combine(folder, ".preparing");
    try
    {
      if (Directory.Exists(staging)) Directory.Delete(staging, recursive: true);
      Directory.CreateDirectory(staging);
      foreach (var path in filesAt.Walk(Profile).Files.Keys)
      {
        if (filesAt.Full(path) is not { } from) continue;
        var to = CloudFolderDisk.Full(staging, path);
        Directory.CreateDirectory(Path.GetDirectoryName(to)!);
        File.Copy(from, to);
      }
      Directory.Move(staging, target);
    }
    catch (Exception e) when (e is IOException or UnauthorizedAccessException)
    {
      try { if (Directory.Exists(staging)) Directory.Delete(staging, recursive: true); } catch (Exception f) when (f is IOException or UnauthorizedAccessException) { }
      log(Profile.Words.SafetyCopyFailed);
      return false;
    }
    SetControl("safetyCopy", target);
    return true;
  }

  // ---- Adding (the cloud.folder_add tool) ----

  /// Copies a file or folder into the top of the folder under a free name ("Name", "Name 2", ...). Returns the new path.
  /// Never the folder itself, anything inside it, or a folder that holds it.
  public string Add(string source)
  {
    string from;
    try { from = Path.TrimEndingDirectorySeparator(Path.GetFullPath(source)); }
    catch (Exception e) when (e is ArgumentException or NotSupportedException or PathTooLongException) { throw new CloudFailure("invalid_request"); }
    var mine = Folder;
    // The cloud.folder_add tool is the Cloud folder's; a project's folders are added to by hand.
    if (filesAt.IsMany) throw new CloudFailure("invalid_request");
    if (string.Equals(from, mine, StringComparison.OrdinalIgnoreCase) || from.StartsWith(mine + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase)
      || mine.StartsWith(from + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase) || !(File.Exists(from) || Directory.Exists(from)))
      throw new CloudFailure("invalid_request");
    if (!FolderPresent()) Directory.CreateDirectory(Folder);
    var name = Path.GetFileName(from);
    var dot = name.LastIndexOf('.');
    string stem = dot > 0 ? name[..dot] : name, ext = dot > 0 ? name[dot..] : "";
    for (var number = 1; number <= 99; number++)
    {
      var candidate = number == 1 ? name : stem + " " + number.ToString(CultureInfo.InvariantCulture) + ext;
      var target = Path.Combine(Folder, candidate);
      if (File.Exists(target) || Directory.Exists(target)) continue;
      if (File.Exists(from)) File.Copy(from, target);
      else CopyFolder(from, target);
      dirty = true;
      return target;
    }
    throw new CloudFailure("invalid_request");
  }
  private static void CopyFolder(string from, string to)
  {
    Directory.CreateDirectory(to);
    foreach (var entry in new DirectoryInfo(from).EnumerateFileSystemInfos())
    {
      if ((entry.Attributes & FileAttributes.ReparsePoint) != 0) continue;
      var target = Path.Combine(to, entry.Name);
      if ((entry.Attributes & FileAttributes.Directory) != 0) CopyFolder(entry.FullName, target);
      else File.Copy(entry.FullName, target);
    }
  }

  // ---- A store the app fills itself (artifacts) ----

  /// Writes one file into this owner's folder (the app's artifacts store) inside a job, so it never races an arrival
  /// being placed: a new file only when none is there (`expecting` null), else only over exactly `expecting`.
  public async Task StoreWriteAsync(string relative, byte[] bytes, long? modified, string? expecting)
  {
    await Enter();
    try
    {
      if (Profile.Refusal(relative) is not null || bytes.LongLength > Profile.MaximumFileBytes || filesAt.CaseClash(relative)) throw new CloudFailure("unsafe_configuration");
      if (!FolderPresent() || Control("folderMissing") == "1" || DeleteState().Mark(relative) is not null) throw new CloudFailure("unavailable");
      if (ReadLocal(relative).Kind == CloudFolderDisk.Kind.Absent && Base(relative) is not null) throw new CloudFailure("unavailable");
      WriteLocal(relative, bytes, expecting);
      if (modified is { } at) SetLocalModified(relative, at);
      dirty = true;
    }
    finally { Leave(); }
  }
  /// The page's remove is explicit Everywhere. Tools pass their AI actor through DeleteItemsAsync instead.
  public async Task StoreRemoveAsync(string relative, string expecting)
  {
    var actor = PersonActor();
    await Enter();
    try
    {
      if (StreamPath(relative))
      {
        if (InspectLocal(relative)?.Hash != expecting) throw new CloudFailure("version_changed");
        RemoveItem(relative, actor.Intent(relative, CloudDeleteScope.Everywhere), Core()); return;
      }
      if (ReadLocal(relative) is not { IsFile: true } held || Hash(held.Bytes!) != expecting) throw new CloudFailure("version_changed");
      RemoveItem(relative, actor.Intent(relative, CloudDeleteScope.Everywhere), Core());
    }
    finally { Save(); Leave(); }
  }

  // ---- The sync's adapter ----

  public IReadOnlyCollection<string> Domains => [Profile.Domain];
  public bool FeedRead()
  {
    if (HasReadCloud()) return false;
    MarkCloudRead();
    return true;
  }
  public async Task SettleAsync(CancellationToken ct)
  {
    await busy.WaitAsync(ct);
    try { Save(); } finally { Leave(); }
  }

  /// This PC's journal since the last committed capture, each removal preceded by its about-record (or withdrawn).
  public async Task<CloudCapture> CaptureAsync(Func<long> stampNow, CancellationToken ct)
  {
    // A batch that follows another in the same round does not look again (the owner's timer keeps looking).
    if (!more || Profile.CaptureBytes is null) await LookIfDueAsync();
    await Enter();
    try
    {
      var engine = Core();
      var operations = new List<CloudOperation>();
      var reached = engine.Cursor;
      var reachedPart = engine.CursorPart;
      // Batched kinds (project folders): at most `CaptureBytes` of file pieces per capture; a large file goes over
      // several captures, its place kept by `CursorPart`.
      var budget = Profile.CaptureBytes;
      long taken = 0;
      var skip = engine.CursorPart;
      foreach (var row in engine.JournalAfter(engine.Cursor))
      {
        ct.ThrowIfCancellationRequested();
        IReadOnlyList<CloudOperation> records;
        var whole = true;
        try
        {
          if (budget is { } cap && row.Kind != "archive")
          {
            var total = CloudMemoryFormat.PartCount(row.RawBytes);
            var room = (int)Math.Clamp((cap - taken + CloudMemoryFormat.PartBytes - 1) / CloudMemoryFormat.PartBytes, 1, total);
            records = engine.Operations(row, skip, room);
            whole = skip + records.Count >= total;
          }
          else records = TravelOperations(skip > 0 ? engine.Operations(row).Skip(skip).ToArray() : engine.Operations(row));
        }
        catch (CloudFailure failure) when (failure.Code is "unavailable" or "checksum_mismatch") { break; }
        operations.AddRange(records);
        taken += records.Count * (long)CloudMemoryFormat.PartBytes;
        if (!whole) { reachedPart = skip + records.Count; break; }
        reached = row.Seq; reachedPart = 0; skip = 0;
        if (operations.Count >= 1024 || budget is { } limit && taken >= limit) break;
      }
      Save();
      return new CloudCapture(operations, () =>
      {
        busy.Wait();
        try
        {
          if (reached > engine.Cursor || reached == engine.Cursor && reachedPart > engine.CursorPart) { engine.Cursor = reached; engine.CursorPart = reachedPart; }
          more = engine.LastSeq > engine.Cursor;
          Save();
        }
        finally { busy.Release(); }
      });
    }
    finally { Leave(); }
  }
  /// More of this PC's journal waits to be handed over.
  public bool MoreToCapture => more;
  public long? CaptureBytes => Profile.CaptureBytes;

  /// Refusals before anything is staged: another domain, an unreadable record, a key that is not `file/<source>/<path>`,
  /// a path this kind never carries, a file over the limit.
  public CloudFolderEngine.Part Describe(CloudOperation operation)
  {
    if (operation.Domain != Profile.Domain) throw new CloudFailure("invalid_request");
    var part = Core().Check(operation);
    if (Profile.Refusal(part.Relative) is not null || part.Bytes > Profile.MaximumFileBytes) throw new CloudFailure("invalid_request");
    return part;
  }

  public async Task ApplyAsync(CloudOperation operation, CloudImportOrigin origin, CancellationToken ct)
  {
    await Enter();
    try
    {
      if (CloudFileDeleteRecords.IsAbout(operation))
      {
        // A damaged, newer-format, misplaced or forged about-record is a refusal of that one record; its removal is
        // then applied the safe way.
        if (operation.Domain != Profile.Domain) { Book.Refused.Add(operation.OpId); throw new CloudFailure("invalid_request"); }
        Book.SaveAbout(operation, origin.DeviceId);
        return;
      }
      var item = Describe(operation);
      var arrivalPermission = Permission(item.Relative);
      // Below 2 GB free nothing that arrives is kept; the records wait (tried again at the next round) and the page says
      // why. (Windows has no parking of an incoming record, so the round stops here and resumes by itself.)
      if (CheckDisk()) throw new CloudFailure("unavailable");
      var engine = Core();
      FinishArrivedRemovals(engine);
      CloudDeleteTravelRemoval? travel = null;
      var cloudOnly = false;
      if (item.Archive)
      {
        travel = Book.ArrivedRemoval(operation, item.Relative, origin.DeviceId, deleteRuleAnnounced(origin.DeviceId.ToLowerInvariant()));
        cloudOnly = travel.Intent?.Scope == CloudDeleteScope.Cloud;
      }
      // His unsent edits are recorded first, so an arrival can never pass for a successor of an edit it never saw.
      if (HasReadCloud() && everyDeviceUnderstands())
      {
        if (!cloudOnly) { try { _ = Settle(item.Relative, engine); } catch (CloudFailure e) when (e.Code is "unsafe_configuration" or "version_changed") { } }
        CompareCopy(engine, [item.Relative]);
      }
      CloudFolderEngine.Placement ForBytes(string path, byte[] bytes) => arrivalPermission?.IsCurrent == true ? Projection(path, bytes) : new(false, "local-excluded");
      CloudFolderEngine.Placement ForSize(string path, long bytes) => arrivalPermission?.IsCurrent == true ? ProjectionSize(path, bytes) : new(false, "local-excluded");
      var status = engine.Apply(item, ForBytes, ForSize);
      if (!item.Archive)
      {
        // A new version from another device: the place is in the Cloud again, its old "Cloud" choice is forgotten.
        Book.Cleared.Remove(item.Relative);
        // Kept beside under a plain new name; never placed over the other file, never a removal.
        if (status is not null)
        {
          state.Arrived.Add(item.Relative);
          if (arrivalPermission?.IsCurrent != true) NotePlacementWait(item.Relative, "the project folder cannot be written on this PC now");
          if (!state.ArrivalVersions.ContainsKey(item.Identity)) state.ArrivalVersions[item.Identity] = new ArrivalRow { Path = item.Relative,
            CaseClash = DeleteState().Mark(item.Relative) is null && (CloudFolderDisk.CaseClash(CopyRoot, item.Relative) || filesAt.CaseClash(item.Relative)) };
          foreach (var descendant in engine.RetainedDescendants(item.Relative))
            state.ArrivalVersions.TryAdd(descendant.Identity, new ArrivalRow { Path = descendant.Relative,
              CaseClash = DeleteState().Mark(descendant.Relative) is null && (CloudFolderDisk.CaseClash(CopyRoot, descendant.Relative) || filesAt.CaseClash(descendant.Relative)) });
        }
      }
      else
      {
        Book.SaveHead(item.Relative, item.Version, item.Parents, operation.CreatedAt, origin.DeviceId.ToLowerInvariant(),
          travel ?? new CloudDeleteTravelRemoval(CloudFileDeleteRecords.SafeIntent(operation, item.Relative, origin.DeviceId)));
        if (arrivalPermission?.IsCurrent == true) RetryRemovalHeads(engine);
      }
      if (arrivalPermission?.IsCurrent == true) PlaceArrivals(engine);
    }
    finally { Leave(); } // The sync makes the whole imported pack durable in SettleAsync before acknowledging it.
  }

  /// A version the engine kept beside the copy (made apart from the copy's version): the newer of the two goes into the
  /// copy (and from there into his folder); the other is kept 30 days.
  private void KeptBeside(CloudFolderEngine.Part item, CloudFolderEngine engine)
  {
    if (item.Bytes > CloudFolderDisk.InMemoryBytes || CloudFolderDisk.StampOf(CopyRoot, item.Relative)?.Bytes > CloudFolderDisk.InMemoryBytes)
    { KeptBesideStream(item, engine); return; }
    if (engine.CurrentVersion(item.Relative) is not { } current || current.Version == item.Version || current.RawHash == item.ResourceHash
      || CloudFolderDisk.Read(CopyRoot, item.Relative) is not { IsFile: true } copy || Hash(copy.Bytes!) != current.RawHash
      || engine.RetainedBytes(item.ResourceHash) is not { } arrivedBytes) return;
    var t = now();
    var ancestor = engine.Follows(item.Relative, current.Parents, item.Version);
    var successor = engine.Follows(item.Relative, item.Parents, current.Version);
    var fairTimes = filesAt.IsMany || startedFresh;
    var pick = ancestor ? CloudBootFilesNewest.Local : successor ? CloudBootFilesNewest.Arrived
      : CloudBootFilesFormat.Newest(new(current.CreatedAt, current.OriginDevice, !fairTimes && current.Parents.Count == 0),
        new(item.Op.CreatedAt, item.Op.OriginDevice, !fairTimes && item.Parents.Count == 0), t);
    var key = ItemKey(item.Relative);
    if (pick == CloudBootFilesNewest.Local)
    {
      KeepVersion(key, Name(item.Relative), Place(item.Relative), item.Op.CreatedAt, item.Op.OriginDevice, arrivedBytes, t);
      return;
    }
    // The arrived one is newer: it becomes the copy's bytes, then reaches his folder. The copy's row ADOPTS the arrived
    // version, so nothing is journaled or uploaded again.
    KeepVersion(key, Name(item.Relative), Place(item.Relative), current.CreatedAt, current.OriginDevice, copy.Bytes!, t);
    WriteCopy(item.Relative, arrivedBytes, current.RawHash);
    CloudFolderDisk.SetModified(CopyRoot, item.Relative, item.Op.CreatedAt);
    engine.AdoptArrival(item.Relative, item.Version, item.Parents, item.Op.CreatedAt, item.ResourceHash, arrivedBytes.LongLength, item.Op.OriginDevice);
    state.Lines[item.Relative] = new LineRow { Device = item.Op.OriginDevice, KeptUntil = t + CloudBin.KeptFor, At = t };
    CompareCopy(engine, [item.Relative]);
  }
  /// A file that arrived under a name that differs only by capitals from one here: written beside it as
  /// "plan (from MacBook Pro).md" (once). True when handled.
  private bool KeptBesideByCapitals(CloudFolderEngine.Part item, CloudFolderEngine engine)
  {
    if (item.Bytes > CloudFolderDisk.InMemoryBytes) return KeptBesideStreamByCapitals(item, engine);
    if (engine.RetainedBytes(item.ResourceHash) is not { } bytes || !FolderPresent()) return false;
    var device = deviceName(item.Op.OriginDevice.ToLowerInvariant()) ?? "another device";
    var slash = item.Relative.LastIndexOf('/');
    var parent = slash < 0 ? "" : item.Relative[..slash];
    var name = Name(item.Relative);
    for (var number = 1; number <= 99; number++)
    {
      var besideName = CloudFolderFormat.BesideName(name, device, number);
      var beside = parent.Length == 0 ? besideName : parent + "/" + besideName;
      if (Profile.Refusal(beside) is not null || CloudFolderRules.WindowsCannotHold(beside)) return false;
      var there = ReadLocal(beside);
      if (there.IsFile) { if (Hash(there.Bytes!) == item.ResourceHash) return true; continue; }
      if (there.Kind == CloudFolderDisk.Kind.Blocked || filesAt.CaseClash(beside)) continue;
      WriteLocal(beside, bytes, null);
      if (ReadLocal(beside) is not { IsFile: true } written || Hash(written.Bytes!) != item.ResourceHash) return false;
      dirty = true;
      return true;
    }
    return false;
  }

  // ---- The delete rule ----

  public CloudLocalMark? LocalMark(string path) => DeleteState().Mark(path)?.Mark;
  public CloudDeleteIntent? PendingDeleteIntent(string path) => DeleteState().Intent(path);
  private bool RootUnavailable()
  {
    // Project folders: a whole walk per arrival would be costly; a project not on this PC simply waits (`Locate`).
    if (filesAt.IsMany) return filesAt.All.Count == 0;
    var walk = filesAt.Walk(Profile);
    return !walk.Present || !walk.Reliable || walk.Files.Count == 0 && state.Base.Count > 0;
  }
  /// J-7: bytes this place held before (the copy now, this PC's own journal, or what arrived).
  private bool WasCloudVersion(string path, string hash, CloudFolderEngine engine) =>
    CloudFolderDisk.Read(CopyRoot, path) is { IsFile: true } copy && Hash(copy.Bytes!) == hash || engine.KnownVersion(path, hash);
  private CloudDeleteItem DeleteItem(string path) => new(path, Profile.KeeperKind, Name(path), path);
  public CloudDeleteActor PersonActor() =>
    new(CloudDeleteBy.Person, DeviceId, deviceName(DeviceId) ?? CloudDeleteWords.ThisPc, null, null, now(), Guid.NewGuid().ToString("D"));
  private CloudBinGroup GroupOf(CloudDeleteIntent intent, string path)
  {
    var name = deviceName(intent.Mac.ToLowerInvariant()) ?? (intent.Mac.ToLowerInvariant() == DeviceId ? CloudDeleteWords.ThisPc : CloudDeleteWords.AnotherDevice);
    return new(intent.Group, intent.By, name, intent.Session, intent.Agent, intent.At, [DeleteItem(path)]);
  }

  /// The gate is read again HERE, at send time, and the queue never waits for it. Closed: an "Everywhere" removal goes
  /// in the old compatible form (no about-record); a "Cloud" removal is withdrawn (not sent; the next look puts the
  /// file back in sync). Nothing new-format ever reaches an older build.
  public IReadOnlyList<CloudOperation> TravelOperations(IReadOnlyList<CloudOperation> operations)
  {
    var result = new List<CloudOperation>();
    foreach (var operation in operations)
    {
      if (operation.Kind == "archive")
      {
        var path = operation.Source.RecordId["file/".Length..][(Profile.SourceId.Length + 1)..];
        var intent = Book.IntentFor(operation, path);
        // Never attach a newer delete's intent to an older journal entry at the same path.
        if (intent is null && Book.Sending.ContainsKey(path)) throw new CloudFailure("unavailable");
        if (intent is not null)
        {
          if (Book.Withdrawn.ContainsKey(operation.OpId)) continue;
          if (deleteRuleOpen()) result.Add(CloudFileDeleteRecords.Operation(operation, intent));
          else if (intent.Scope == CloudDeleteScope.Cloud)
          {
            var parents = operation.Payload is CloudJson.Object o && o["parents"] is CloudJson.Array list ? list.Items.Select(x => x.AsString ?? "").ToList() : [];
            Book.Withdrawn[operation.OpId] = new CloudFileDeleteBook.WithdrawnRow { Place = path, Parents = parents };
            dirty = true;
            continue;
          }
        }
      }
      result.Add(operation);
    }
    return result;
  }
  /// Record the journal's exact removal id before exposing it to the sync.
  private void RememberRemovalMetadata(string path, CloudDeleteIntent _, CloudFolderEngine engine)
  {
    if (Book.Sending.TryGetValue(path, out var row))
    {
      var saved = new CloudDeleteIntent(path, CloudDeleteText.Scope(row.Scope) ?? CloudDeleteScope.Everywhere, CloudDeleteText.By(row.By) ?? CloudDeleteBy.Person,
        row.Mac, row.Session, row.Agent, row.At, row.Group);
      var found = engine.JournalAfter(row.AfterSeq).FirstOrDefault(j => j.Path == path && j.Kind == "archive") ?? throw new CloudFailure("unavailable");
      Book.SaveAbout(CloudFileDeleteRecords.Operation(engine.Operations(found)[0], saved), DeviceId);
    }
    Book.Sending.Remove(path);
    Changed?.Invoke();
  }

  /// The single-item removal. Its intent is written HERE and lives only inside this call: any failure before the engine
  /// has journaled the removal clears it and undoes what was done, so a press that showed an error can never delete
  /// anything afterwards. Only a crash past the Bin step leaves an intent, and only such an intent is resumed.
  /// `wasHere`: his file was in the folder when the act began (false for a removal an AI already made in the folder).
  private void RemoveItem(string path, CloudDeleteIntent intent, CloudFolderEngine engine, bool wasHere = true)
  {
    // Undo restores only a file this act found here. A local-only absence is not undone by a failed Cloud delete.
    if (LocalKind(path) == CloudFolderDisk.Kind.Absent) wasHere = false;
    if (Profile.Refusal(path) is not null || filesAt.CaseClash(path) || CloudFolderDisk.CaseClash(CopyRoot, path) || !HasReadCloud() || !everyDeviceUnderstands())
      throw new CloudFailure("unavailable");
    if (intent.Scope == CloudDeleteScope.Cloud && !deleteRuleOpen()) throw new CloudFailure("invalid_request");
    Book.Cleared.Remove(path);
    DeleteState().PutIntent(intent);
    try
    {
      if (StreamPath(path)) { JournalStreamRemoval(path, intent, engine); return; }
      if (intent.Scope == CloudDeleteScope.Everywhere && ReadLocal(path) is { IsFile: true } local)
      {
        DeleteState().ClearMark(path);
        var copy = CloudFolderDisk.Read(CopyRoot, path);
        var copyHash = copy.IsFile ? Hash(copy.Bytes!) : null;
        if (Hash(local.Bytes!) != copyHash)
        {
          if (copy.IsFile) KeepVersion(ItemKey(path), Name(path), Place(path), now(), DeviceId, copy.Bytes!, now());
          WriteCopy(path, local.Bytes!, copyHash);
        }
        CompareCopy(engine, [path]);
      }
      JournalRemoval(path, intent, engine);
    }
    catch (Exception error) when (error is CloudFailure or IOException or UnauthorizedAccessException or CloudDeleteRuleException)
    {
      if (engine.CurrentVersion(path) is null && Book.Binned.ContainsKey(path))
      {
        // The engine journaled the removal after all: it is done; only its bookkeeping is finished.
        FinishJournaled(path, intent, engine);
        return;
      }
      AbandonRemoval(path, intent.Scope, engine, wasHere);
      throw;
    }
  }
  /// Undo an act that never reached the engine's journal. Its own markers are cleared LAST; an undo that fails half-way
  /// stays recorded and the next look's recovery runs it again, never the delete.
  private void AbandonRemoval(string path, CloudDeleteScope scope, CloudFolderEngine engine, bool restoreLocal)
  {
    try
    {
      Book.Undo[path] = new CloudFileDeleteBook.UndoRow { Scope = CloudDeleteText.Raw(scope), Restore = restoreLocal };
      Save();
      if (Book.Binned.TryGetValue(path, out var binned) && engine.CurrentVersion(path) is not null)
      {
        if (KeptStreamFile(binned) is { } stream)
        {
          if (CloudFolderDisk.KindOf(CopyRoot, path) == CloudFolderDisk.Kind.Absent) WriteCopyFile(path, stream, null);
          if (scope == CloudDeleteScope.Everywhere && restoreLocal && LocalKind(path) == CloudFolderDisk.Kind.Absent) WriteLocalFile(path, stream, null);
          TakeStreamBin(path, now()); Book.Bin.Remove(path);
        }
        var bytes = keeper.Content(Profile.KeeperKind, binned);
        if (CloudFolderDisk.Read(CopyRoot, path).Kind == CloudFolderDisk.Kind.Absent && bytes is not null) WriteCopy(path, bytes, null);
        if (scope == CloudDeleteScope.Everywhere && restoreLocal && ReadLocal(path).Kind == CloudFolderDisk.Kind.Absent && bytes is not null)
          WriteLocal(path, bytes, null);
        if (ReadLocal(path).IsFile && keeper.Get(ItemKey(path))?.Sha256 == binned)
        {
          TakeFromBin(ItemKey(path), now());
          Book.Bin.Remove(path);
        }
      }
      DeleteState().ClearIntent(path);
      Book.Binned.Remove(path);
      Book.Sending.Remove(path);
      Book.Undo.Remove(path);
    }
    catch (Exception e) when (e is CloudFailure or IOException or UnauthorizedAccessException) { Report(e); }
  }
  /// One removal of this PC: Bin first, then his file (Everywhere), then the private copy, then the engine journals it.
  private void JournalRemoval(string path, CloudDeleteIntent intent, CloudFolderEngine engine)
  {
    // Pin the format for this act: a gate change meanwhile must never turn Cloud into old Everywhere.
    var modern = deleteRuleOpen();
    if (intent.Scope == CloudDeleteScope.Cloud && !modern) throw new CloudFailure("invalid_request");
    if (engine.CurrentVersion(path) is { } current)
    {
      byte[]? retained = null;
      if (CloudFolderDisk.Read(CopyRoot, path) is { IsFile: true } copy) retained = copy.Bytes;
      else if (keeper.Get(ItemKey(path)) is { } binned && binned.Sha256 == current.RawHash)
      {
        // A crash after the copy went, before the journal: the copy is made again from the Bin to finish.
        retained = keeper.Content(Profile.KeeperKind, binned.Sha256);
        if (retained is not null) WriteCopy(path, retained, null);
      }
      if (retained is null || Hash(retained) != current.RawHash) throw new CloudFailure("unavailable");
      var local = ReadLocal(path);
      if (local.Kind == CloudFolderDisk.Kind.Blocked) throw new CloudFailure("unsafe_configuration");
      if (intent.Scope == CloudDeleteScope.Everywhere && local.IsFile && Hash(local.Bytes!) != current.RawHash) throw new CloudFailure("version_changed");
      if (!EnsureSafetyCopy()) throw new CloudFailure("unavailable");
      KeepBinnedHistory(path, Hash(retained));
      var group = GroupOf(intent, path);
      keeper.Put(Profile.KeeperKind, ItemKey(path), Name(path), Place(path), path, intent.At, intent.Mac, retained, Profile.Listed(path), now(), group);
      Book.Bin[path] = CloudFileDeleteBook.Store(group);
      // Past the Bin step: only from here does a crash leave an intent that a restart resumes.
      Book.Binned[path] = current.RawHash;
      Save();
      CrashPointForTests?.Invoke("press:afterBin");
      if (intent.Scope == CloudDeleteScope.Everywhere && local.IsFile) RemoveLocal(path, Hash(local.Bytes!));
      // Persist attribution first, then bind its exact journal id.
      if (modern)
      {
        CompareCopy(engine);
        Book.Sending[path] = new CloudFileDeleteBook.SendingRow
        {
          Scope = CloudDeleteText.Raw(intent.Scope), By = CloudDeleteText.Raw(intent.By), Mac = intent.Mac, Session = intent.Session, Agent = intent.Agent,
          At = intent.At, Group = intent.Group, AfterSeq = engine.LastSeq
        };
        Save();
      }
      RemoveCopy(path, current.RawHash);
      CrashPointForTests?.Invoke("press:afterCopy");
      CompareCopy(engine, [path]);
      if (engine.CurrentVersion(path) is not null) throw new CloudFailure("unavailable");
    }
    else if (!Book.Binned.ContainsKey(path))
    {
      // Nothing in the Cloud to remove: an item that was never in the Cloud is refused.
      throw new CloudFailure("unavailable");
    }
    FinishJournaled(path, intent, engine);
  }
  /// After the engine journaled the removal: bind its about-record, then clear the act. Never an error for the person.
  private void FinishJournaled(string path, CloudDeleteIntent intent, CloudFolderEngine engine)
  {
    try
    {
      RememberRemovalMetadata(path, intent, engine);
      SetBase(path, null);
      // "Only on this PC" only where this PC has the file.
      if (intent.Scope == CloudDeleteScope.Cloud && LocalKind(path) == CloudFolderDisk.Kind.File) DeleteState().PutMark(new CloudDeleteMark(path, CloudLocalMark.OnlyOnThisPc, intent.At));
      else DeleteState().ClearMark(path);
      DeleteState().ClearIntent(path);
      Book.Binned.Remove(path);
      state.Gone.Remove(path);
    }
    catch (Exception e) when (e is CloudFailure or CloudDeleteRuleException) { Report(e); }
    dirty = true;
    Save();
  }

  /// One press or tool call: each item on its own, one group. An item that fails is named in the log and the rest go on;
  /// the group lists what was removed. Throws only when nothing could be removed.
  public async Task<CloudBinGroup> DeleteItemsAsync(IReadOnlyList<CloudDeleteItem> items, CloudDeleteScope scope, CloudDeleteActor by)
  {
    await Enter();
    try
    {
      var engine = Core();
      if (items.Count == 0 || items.Select(i => i.Id).Distinct().Count() != items.Count || items.Any(i => Profile.Refusal(i.Id) is not null)) throw new CloudFailure("invalid_request");
      if (scope == CloudDeleteScope.Cloud && !deleteRuleOpen()) throw new CloudFailure("invalid_request");
      FinishArrivedRemovals(engine);
      var removed = new List<CloudDeleteItem>();
      var failed = new List<string>();
      Exception? first = null;
      foreach (var item in items)
      {
        try
        {
          Book.SetRowError(item.Id, null, now());
          RemoveItem(item.Id, by.Intent(item.Id, scope), engine);
          removed.Add(item);
        }
        catch (Exception error) when (error is CloudFailure or IOException or UnauthorizedAccessException or CloudDeleteRuleException)
        {
          first ??= error;
          failed.Add(Name(item.Id));
          // The page reads it per row from `RowErrors()`.
          Book.SetRowError(item.Id, CloudFileDeleteRecords.NotRemovedLine, now());
        }
      }
      if (failed.Count > 0) log(Profile.Label + " delete: " + removed.Count.ToString(CultureInfo.InvariantCulture) + " removed, not removed: " + CloudFolderFormat.Names(failed));
      if (removed.Count == 0 && first is not null) throw first;
      return new CloudBinGroup(by.Group, by.By, by.MacName, by.Session, by.Agent, by.At, removed);
    }
    finally { Save(); Leave(); }
  }
  public Task<IReadOnlyList<CloudNotHereItem>> NotHereAsync() =>
    Task.FromResult<IReadOnlyList<CloudNotHereItem>>(DeleteState().Marks().Where(m => Profile.Listed(m.Place)).Select(m => new CloudNotHereItem(DeleteItem(m.Place), m.Mark, m.At)).ToArray());
  /// The one line per row whose delete did not happen, by item id. The line goes when the person acts on that row again.
  public IReadOnlyDictionary<string, string> RowErrors() => Book.RowErrors.ToDictionary(r => r.Key, r => r.Value.Line);

  /// A "Cloud" removal withdrawn at send time: nothing was removed from the Cloud; this PC's copy and engine come back on
  /// top of the version the other devices hold, the mark, Bin entry and intent go, and the file syncs normally again.
  private void WithdrawCloudRemovals(CloudFolderEngine engine)
  {
    foreach (var (operation, row) in Book.Withdrawn.Where(w => !w.Value.Done).ToArray())
    {
      var path = row.Place;
      try
      {
        if (WithdrawStreamRemoval(path, row, engine)) continue;
        if (engine.CurrentVersion(path) is null)
        {
          byte[]? bytes = null;
          var here = false;
          if (ReadLocal(path) is { IsFile: true } local) { bytes = local.Bytes; here = true; }
          else if (keeper.Get(ItemKey(path)) is { } kept) bytes = keeper.Content(Profile.KeeperKind, kept.Sha256);
          if (bytes is not null)
          {
            if (CloudFolderDisk.Read(CopyRoot, path).Kind == CloudFolderDisk.Kind.Absent) WriteCopy(path, bytes, null);
            engine.SetNextParents(path, row.Parents);
            SetBase(path, bytes, filesAt.Modified(path) ?? now());
            // In the Cloud, not on this PC when he has no file here; otherwise simply in sync.
            if (here) DeleteState().ClearMark(path);
            else DeleteState().PutMark(new CloudDeleteMark(path, CloudLocalMark.NotOnThisPc, now()));
            CompareCopy(engine, [path]);
          }
          if (keeper.Get(ItemKey(path)) is not null) TakeFromBin(ItemKey(path), now());
          Book.Bin.Remove(path);
        }
        DeleteState().ClearIntent(path);
        Book.Binned.Remove(path);
        Book.SetRowError(path, CloudDeleteWords.CloudNeedsUpdatedDevices, now());
        row.Done = true;
        dirty = true;
      }
      catch (Exception e) when (e is CloudFailure or IOException or UnauthorizedAccessException) { Report(e); }
    }
  }
  public async Task<IReadOnlyList<CloudDeleteItem>> BringBackAsync(IReadOnlyList<CloudDeleteItem> items, CloudBringBackDestination to)
  {
    await Enter();
    try
    {
      var engine = Core();
      if (!FolderPresent()) throw new CloudFailure("unavailable");
      FinishArrivedRemovals(engine);
      var restored = new List<CloudDeleteItem>();
      foreach (var item in items)
      {
        var path = item.Id;
        if (Profile.Refusal(path) is not null) throw new CloudFailure("invalid_request");
        Book.SetRowError(path, null, now());
        Book.Cleared.Remove(path);
        if (StreamPath(path)) { BringBackStream(path, to, engine); restored.Add(item); continue; }
        if (to == CloudBringBackDestination.Cloud)
        {
          if (ReadLocal(path) is not { IsFile: true } local) throw new CloudFailure("unavailable");
          // A Cloud-scope removal archived the copy: a fresh capture inherits that removal's version.
          if (CloudFolderDisk.Read(CopyRoot, path) is { IsFile: true } old) RemoveCopy(path, Hash(old.Bytes!));
          WriteCopy(path, local.Bytes!, null);
          SetBase(path, local.Bytes!, filesAt.Modified(path) ?? now());
          var before = engine.CurrentVersion(path)?.Version;
          CompareCopy(engine, [path]);
          if (engine.CurrentVersion(path)?.Version == before) engine.Resend(path);
          DeleteState().ClearMark(path);
        }
        else
        {
          if (CloudFolderDisk.Read(CopyRoot, path) is not { IsFile: true } copy) throw new CloudFailure("unavailable");
          var local = ReadLocal(path);
          string? hash = null;
          if (local.Kind == CloudFolderDisk.Kind.Blocked) throw new CloudFailure("unsafe_configuration");
          if (local.IsFile)
          {
            if (!EnsureSafetyCopy()) throw new CloudFailure("unavailable");
            KeepMine(path, now(), local.Bytes!, now());
            hash = Hash(local.Bytes!);
          }
          WriteLocal(path, copy.Bytes!, hash);
          DeleteState().ClearMark(path);
          SetBase(path, copy.Bytes!, filesAt.Modified(path) ?? now());
        }
        TakeFromBin(ItemKey(path), now());
        restored.Add(item);
      }
      if (engine.LastSeq > engine.Cursor) Changed?.Invoke();
      return restored;
    }
    finally { Save(); Leave(); }
  }
  /// The group a Bin entry belongs to (its press, or one group per device and day for entries from before the rule).
  private string BinGroupId(CloudFolderKept kept) =>
    Book.Bin.TryGetValue(kept.Path, out var g) ? g.Id : CloudFileDeleteRecords.LegacyGroupId(kept.Device, kept.At, CloudBinEra.BeforeNewRule);
  public Task<IReadOnlyList<CloudBinGroup>> BinGroupsAsync()
  {
    var groups = new List<CloudBinGroup>();
    foreach (var kept in Bin().Where(k => Profile.Listed(k.Path)))
    {
      if (Book.Bin.TryGetValue(kept.Path, out var g)) { groups.Add(CloudFileDeleteBook.Group(g)); continue; }
      var name = deviceName(kept.Device.ToLowerInvariant()) ?? CloudDeleteWords.AnotherDevice;
      groups.Add(CloudFileDeleteRecords.LegacyGroup(DeleteItem(kept.Path), kept.Device, name, kept.At, CloudBinEra.BeforeNewRule));
    }
    return Task.FromResult(CloudFileDeleteRecords.Merge(groups));
  }
  /// "Put back all": every Bin entry of the group comes back, an artifact's description too; one that fails is named in
  /// the log and the rest go on. Answers what came back.
  public async Task<IReadOnlyList<CloudDeleteItem>> PutBackGroupAsync(string group)
  {
    var restored = new List<CloudDeleteItem>();
    var failed = new List<string>();
    foreach (var kept in Bin())
    {
      if (BinGroupId(kept) != group) continue;
      try
      {
        if (await PutBackAsync(kept.Path)) { if (Profile.Listed(kept.Path)) restored.Add(DeleteItem(kept.Path)); }
        else if (Profile.Listed(kept.Path)) failed.Add(kept.Name);
      }
      catch (Exception e) when (e is CloudFailure or IOException or UnauthorizedAccessException) { if (Profile.Listed(kept.Path)) failed.Add(kept.Name); }
    }
    if (failed.Count > 0) log(Profile.Label + " Put back all: " + restored.Count.ToString(CultureInfo.InvariantCulture) + " back, not back: " + CloudFolderFormat.Names(failed));
    return restored;
  }
  public async Task DeleteForGoodAsync(IReadOnlyList<CloudDeleteItem> items)
  {
    await Enter();
    try
    {
      foreach (var item in items)
      {
        if (Profile.Refusal(item.Id) is not null) throw new CloudFailure("invalid_request");
        keeper.DeleteForGood(ItemKey(item.Id));
        DropStreamBin(item.Id);
        Book.Bin.Remove(item.Id);
      }
    }
    finally { Save(); Leave(); }
  }

  // ---- Removals that arrived ----

  /// Every saved arrived removal on its own: one that fails waits for the next look and stops nothing; one that can never
  /// apply is dropped with one log line.
  private void RetryRemovalHeads(CloudFolderEngine engine)
  {
    if (Book.Heads.Count == 0 || RootUnavailable()) return;
    foreach (var head in Book.Heads.Values.Select(CloudFileDeleteBook.HeadOf).ToArray())
    {
      try { ApplyHead(head, engine); }
      catch (Exception e) when (e is CloudFailure or IOException or UnauthorizedAccessException) { Report(e); }
    }
  }
  private void DropHead(CloudFileDeleteRecords.Head head, string why)
  {
    Book.DropHead(head.Place);
    log(Profile.Label + " delete rule: an arrived removal of " + Name(head.Place) + " was dropped (" + why + "); nothing was removed");
  }
  private void ApplyHead(CloudFileDeleteRecords.Head head, CloudFolderEngine engine)
  {
    var path = head.Place;
    if (Profile.Refusal(path) is not null) { DropHead(head, "this file does not travel"); return; }
    if (engine.CurrentVersion(path) is not { } current) { DropHead(head, "it was never in the Cloud on this PC"); return; }
    // An edit made on top of the removed version wins (ancestry, never dates).
    if (!head.Parents.Contains(current.Version)) return;
    CloudDeleteTravelRemoval travel;
    try { travel = head.Travel; } catch (CloudDeleteRuleException) { DropHead(head, "it could not be read"); return; }
    if (StreamPath(path) || engine.RetainedFile(current.RawHash)?.Bytes > CloudFolderDisk.InMemoryBytes)
    { ApplyStreamHead(head, engine, current, travel); return; }
    var local = ReadLocal(path);
    if (local.Kind == CloudFolderDisk.Kind.Blocked) return;
    var cloudScope = travel.Intent?.Scope == CloudDeleteScope.Cloud;
    var binGroup = travel.Intent is { } intent ? GroupOf(intent, path)
      : CloudFileDeleteRecords.LegacyGroup(DeleteItem(path), head.Mac, deviceName(head.Mac.ToLowerInvariant()) ?? CloudDeleteWords.AnotherDevice, head.At, CloudBinEra.OlderVersion);
    if (cloudScope)
    {
      // Scope Cloud never touches a device's file, including a differing local edit. The Cloud copy goes to the Bin.
      if (CloudFolderDisk.Read(CopyRoot, path) is { IsFile: true } copy)
      {
        if (!EnsureSafetyCopy()) return;
        KeepBinnedHistory(path, Hash(copy.Bytes!));
        keeper.Put(Profile.KeeperKind, ItemKey(path), Name(path), Place(path), path, head.At, head.Mac, copy.Bytes!, Profile.Listed(path), now(), binGroup);
        Book.Bin[path] = CloudFileDeleteBook.Store(binGroup);
      }
      // "Only on this PC" only where this PC has the file; with no file there is nothing to bring back.
      if (local.IsFile) DeleteState().PutMark(new CloudDeleteMark(path, CloudLocalMark.OnlyOnThisPc, head.At));
      else DeleteState().ClearMark(path);
    }
    else
    {
      if (local.IsFile && Hash(local.Bytes!) != current.RawHash) return;
      if (!EnsureSafetyCopy()) return;
      var retained = local.IsFile ? local.Bytes : engine.RetainedBytes(current.RawHash);
      if (retained is null) return;
      KeepBinnedHistory(path, Hash(retained));
      keeper.Put(Profile.KeeperKind, ItemKey(path), Name(path), Place(path), path, head.At, head.Mac, retained, Profile.Listed(path), now(), binGroup);
      Book.Bin[path] = CloudFileDeleteBook.Store(binGroup);
      if (local.IsFile) RemoveLocal(path, current.RawHash);
      DeleteState().ClearMark(path);
    }
    // The private copy's removal and the engine's "removed" are one step: the marker is read before anything reconciles,
    // so a crash between them never journals a removal of this PC.
    Book.Applying.Add(path);
    Save();
    CrashPointForTests?.Invoke("arrival:beforeCopy");
    if (CloudFolderDisk.Read(CopyRoot, path) is { IsFile: true } held)
    {
      if (Hash(held.Bytes!) != current.RawHash) { Book.Applying.Remove(path); return; }
      RemoveCopy(path, current.RawHash);
    }
    CrashPointForTests?.Invoke("arrival:afterCopy");
    FinishHead(head, engine);
  }
  private void FinishHead(CloudFileDeleteRecords.Head head, CloudFolderEngine engine)
  {
    engine.AdoptRemoval(head.Place, head.Version, head.Parents, head.At, head.Mac);
    SetBase(head.Place, null);
    state.Gone.Remove(head.Place);
    Book.DropHead(head.Place);
  }
  /// Arrived removals whose private copy was being removed when the app stopped: finished before anything can
  /// reconcile and read the missing copy as this PC's own removal.
  private void FinishArrivedRemovals(CloudFolderEngine engine)
  {
    foreach (var path in Book.Applying.ToArray())
    {
      try
      {
        if (!Book.Heads.TryGetValue(path, out var row)) { Book.Applying.Remove(path); continue; }
        var head = CloudFileDeleteBook.HeadOf(row);
        if (engine.CurrentVersion(path) is not { } current)
        {
          // The engine already holds the removal: only the bookkeeping is left.
          SetBase(path, null);
          Book.DropHead(path);
          continue;
        }
        if (!head.Parents.Contains(current.Version)) { Book.Applying.Remove(path); continue; }
        if (CloudFolderDisk.StampOf(CopyRoot, path)?.Bytes > CloudFolderDisk.InMemoryBytes)
        {
          if (CopyFingerprint(path) != current.RawHash) { Book.Applying.Remove(path); continue; }
          CloudFolderDisk.RemoveFile(CopyRoot, path, current.RawHash);
        }
        else if (CloudFolderDisk.Read(CopyRoot, path) is { IsFile: true } copy)
        {
          if (Hash(copy.Bytes!) != current.RawHash) { Book.Applying.Remove(path); continue; }
          RemoveCopy(path, current.RawHash);
        }
        FinishHead(head, engine);
      }
      catch (Exception e) when (e is CloudFailure or IOException or UnauthorizedAccessException) { Report(e); }
    }
  }

  // ---- This PC's own removals after a restart ----

  /// Resumes ONLY removals already past the Bin step. An intent that never reached the Bin is dropped; one whose file or
  /// Cloud version changed since is dropped too (his newer bytes win). Each on its own: none can stop the look.
  private void RecoverDeleteIntents(CloudFolderEngine engine)
  {
    if (!FolderPresent()) return;
    foreach (var path in DeleteState().IntentPlaces())
    {
      var scope = CloudDeleteScope.Cloud;
      try
      {
        if (DeleteState().Intent(path) is not { } intent) continue;
        scope = intent.Scope;
        // An undo that failed half-way is finished, never the delete it undoes.
        if (Book.Undo.TryGetValue(path, out var undo)) { AbandonRemoval(path, CloudDeleteText.Scope(undo.Scope) ?? CloudDeleteScope.Cloud, engine, undo.Restore); continue; }
        if (LocalKind(path) == CloudFolderDisk.Kind.Blocked) continue;
        if (Profile.Refusal(path) is not null || !Book.Binned.TryGetValue(path, out var binned))
        {
          DeleteState().ClearIntent(path);
          log(Profile.Label + " delete rule: an unfinished delete of " + Name(path) + " that never reached the Bin was dropped; nothing was removed");
          continue;
        }
        if (engine.CurrentVersion(path) is { } current)
        {
          var changed = current.RawHash != binned;
          if (StreamPath(path))
          {
            if (intent.Scope == CloudDeleteScope.Everywhere && InspectLocal(path) is { } stream && stream.Hash != binned) changed = true;
            if (CopyFingerprint(path) is { } copyHash && copyHash != binned) changed = true;
          }
          if (intent.Scope == CloudDeleteScope.Everywhere && ReadLocal(path) is { IsFile: true } local && Hash(local.Bytes!) != binned) changed = true;
          if (CloudFolderDisk.Read(CopyRoot, path) is { IsFile: true } copy && Hash(copy.Bytes!) != binned) changed = true;
          if (changed)
          {
            AbandonRemoval(path, intent.Scope, engine, restoreLocal: false);
            log(Profile.Label + " delete rule: an unfinished delete of " + Name(path) + " was dropped because the file changed since; it is kept");
            continue;
          }
        }
        if (StreamPath(path)) JournalStreamRemoval(path, intent, engine); else JournalRemoval(path, intent, engine);
      }
      catch (Exception e) when (e is CloudFailure or IOException or UnauthorizedAccessException or CloudDeleteRuleException)
      {
        if (engine.CurrentVersion(path) is null) continue;
        AbandonRemoval(path, scope, engine, restoreLocal: false);
        log(Profile.Label + " delete rule: an unfinished delete of " + Name(path) + " could not be finished and was dropped; nothing more was removed");
      }
    }
  }
}
