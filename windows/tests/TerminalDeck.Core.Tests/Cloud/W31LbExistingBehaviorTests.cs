using System.Runtime.InteropServices;
using System.Text;
using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class W31LbExistingBehaviorTests
{
  [DllImport("kernel32.dll", EntryPoint = "CreateHardLinkW", CharSet = CharSet.Unicode, SetLastError = true)]
  [return: MarshalAs(UnmanagedType.Bool)]
  private static extern bool HardLinkWindows(string link, string existing, IntPtr attributes);
  [DllImport("libSystem.B.dylib", EntryPoint = "link", SetLastError = true)]
  private static extern int HardLinkDarwin([MarshalAs(UnmanagedType.LPUTF8Str)] string existing, [MarshalAs(UnmanagedType.LPUTF8Str)] string link);
  [DllImport("libc.so.6", EntryPoint = "link", SetLastError = true)]
  private static extern int HardLinkLinux([MarshalAs(UnmanagedType.LPUTF8Str)] string existing, [MarshalAs(UnmanagedType.LPUTF8Str)] string link);

  [Fact]
  public void An_instruction_file_with_a_second_hard_name_is_read_through_both_names()
  {
    using var f = new CloudFolderFixture(); var first = Path.Combine(f.Base, "CLAUDE.md"); var second = Path.Combine(f.Base, "AGENTS.md");
    File.WriteAllText(first, "shared rules");
    Assert.True(OperatingSystem.IsWindows() ? HardLinkWindows(second, first, IntPtr.Zero)
      : (OperatingSystem.IsMacOS() ? HardLinkDarwin(first, second) : HardLinkLinux(first, second)) == 0);
    Assert.Equal("shared rules", Encoding.UTF8.GetString(CloudBootFilesDisk.Read(f.Base, "CLAUDE.md").Bytes!));
    Assert.Equal("shared rules", Encoding.UTF8.GetString(CloudBootFilesDisk.Read(f.Base, "AGENTS.md").Bytes!));
    Assert.Equal(2, CloudBootFilesDisk.Scan(f.Base, CloudBootFilesPlaceKind.Project).Files.Count);
  }

  [Fact]
  public async Task Folder_bookkeeping_behind_a_link_is_opened_afresh_and_survives_reopen()
  {
    using var f = new CloudFolderFixture(); var state = Path.Combine(f.Base, "state-real"); var link = Path.Combine(f.Base, "state-link");
    Directory.CreateDirectory(state); CloudFolderFixture.LinkFolder(link, state); Directory.CreateDirectory(f.Folder("a"));
    CloudFolderOwner Open() => new(f.DeviceA, f.Folder("a"), link, f.Keeper("a"), () => true, freeDisk: () => 500_000_000_000, now: () => f.Clock.Ms);
    var owner = Open(); owner.MarkCloudRead(); f.Write("a", "plan.md", "first"); await f.Settle(owner);
    owner = Open(); f.Clock.Advance(120_000); f.Write("a", "plan.md", "second"); await f.Settle(owner);
    Assert.Equal(CloudFolderFixture.Hash("second"), Open().Core().CurrentVersion("plan.md")?.RawHash);
    Assert.True(File.Exists(Path.Combine(state, "folder.json")));
  }

  [Fact]
  public async Task An_old_incomplete_instruction_version_does_not_count_as_still_arriving_after_a_newer_one()
  {
    using var f = new CloudFolderFixture(); var root = Path.Combine(f.Base, "project"); Directory.CreateDirectory(root);
    var slot = new CloudMemorySlot(); var source = CloudBootFilesFormat.SourceId(CloudBootFilesPlaceKind.Project, "p");
    var store = Guid.NewGuid().ToString("D"); var key = "file/" + source + "/CLAUDE.md";
    CloudBootFilesAdapter Open() => new(slot, Path.Combine(f.Base, "retained"), f.DeviceB,
      () => new Dictionary<string, string> { ["p"] = root }, () => f.Clock.Ms);
    var adapter = Open(); adapter.FeedRead();
    var old = CloudBootFilesFormat.Records(store, key, source, Guid.NewGuid().ToString("D"), [], Encoding.UTF8.GetBytes(new string('x', 40_000)), f.DeviceA, f.Clock.Ms - 1, "p", "primary");
    await adapter.ApplyAsync(old[0], new(f.DeviceA, 1, null, false), default);
    var newer = CloudBootFilesFormat.Records(store, key, source, Guid.NewGuid().ToString("D"), [], Encoding.UTF8.GetBytes("newer"), f.DeviceA, f.Clock.Ms, "p", "primary");
    foreach (var op in newer) await adapter.ApplyAsync(op, new(f.DeviceA, 2, null, false), default);
    await adapter.SettleAsync(default);
    Assert.Equal("newer", File.ReadAllText(Path.Combine(root, "CLAUDE.md")));
    Assert.Equal(0, Open().WaitingCount);
  }
}
