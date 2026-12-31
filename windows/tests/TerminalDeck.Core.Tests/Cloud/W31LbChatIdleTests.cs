using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class W31LbChatIdleTests
{
  [Fact]
  public async Task Unchanged_chat_rounds_keep_the_state_file_and_later_changes_survive_restart()
  {
    using var f = new CloudFolderFixture(); var service = new CloudChatsFakeService();
    var directory = Path.Combine(f.Base, "chats"); var raw = Path.Combine(f.Base, "raw.txt"); File.WriteAllText(raw, "first");
    var row = new CloudChats.Listed(new("session", "Session", f.Clock.Ms), new(raw));
    var uploader = new CloudChatsUploader(service.Send, directory, () => f.Clock.Ms);
    await uploader.RoundAsync([row]);
    var file = Path.Combine(directory, "state.json"); var stamp = DateTime.UnixEpoch.AddDays(20); File.SetLastWriteTimeUtc(file, stamp);
    var bytes = File.ReadAllBytes(file);
    var serializations = uploader.StateSerializations;
    f.Clock.Advance(30_000); await uploader.RoundAsync([row]);
    Assert.Equal(stamp, File.GetLastWriteTimeUtc(file)); Assert.Equal(bytes, File.ReadAllBytes(file));
    Assert.Equal(serializations, uploader.StateSerializations);
    File.AppendAllText(raw, " plus"); f.Clock.Advance(30_000); await uploader.RoundAsync([row]);
    var reopened = new CloudChatsUploader(service.Send, directory, () => f.Clock.Ms);
    Assert.Equal(10, reopened.Saved.Sessions["session"].Streams["raw"].Length);
  }

  [Fact]
  public async Task A_quiet_saved_chat_keeps_its_pending_deadline_and_accepted_fingerprint_across_reopen()
  {
    using var f = new CloudFolderFixture(); var service = new CloudChatsFakeService(); var directory = Path.Combine(f.Base, "state");
    var file = Path.Combine(f.Base, "chat.json"); File.WriteAllText(file, "{\"events\":[]}");
    var row = new CloudChats.Listed(new("saved", "Saved", f.Clock.Ms), new(Snap: file));
    var uploader = new CloudChatsUploader(service.Send, directory, () => f.Clock.Ms); await uploader.RoundAsync([row]);
    var pending = uploader.Saved.Sessions["saved"].SnapChangedAt; Assert.NotNull(pending);
    uploader = new CloudChatsUploader(service.Send, directory, () => f.Clock.Ms); Assert.Equal(pending, uploader.Saved.Sessions["saved"].SnapChangedAt);
    f.Clock.Advance(CloudChats.SnapQuietMs); await uploader.RoundAsync([row]);
    var sha = uploader.Saved.Sessions["saved"].SnapSha; Assert.NotNull(sha);
    Assert.Equal(sha, new CloudChatsUploader(service.Send, directory, () => f.Clock.Ms).Saved.Sessions["saved"].SnapSha);
    var serializations = uploader.StateSerializations; f.Clock.Advance(30_000); await uploader.RoundAsync([row]); Assert.Equal(serializations, uploader.StateSerializations);
  }

  [Fact]
  public async Task A_failed_save_is_retried_on_an_unchanged_round()
  {
    using var f = new CloudFolderFixture(); var service = new CloudChatsFakeService(); var directory = Path.Combine(f.Base, "state");
    File.WriteAllText(directory, "obstruction"); var raw = Path.Combine(f.Base, "raw.txt"); File.WriteAllText(raw, "chat");
    var row = new CloudChats.Listed(new("session", "Session", f.Clock.Ms), new(raw));
    var uploader = new CloudChatsUploader(service.Send, directory, () => f.Clock.Ms); await uploader.RoundAsync([row]);
    File.Delete(directory); await uploader.RoundAsync([row]);
    Assert.Equal(4, new CloudChatsUploader(service.Send, directory, () => f.Clock.Ms).Saved.Sessions["session"].Streams["raw"].Length);
  }
}
