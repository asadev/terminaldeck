using System.Text;
using TerminalDeck.Core.Accounts;
using TerminalDeck.Core.Platform;
using TerminalDeck.Core.Sessions;

namespace TerminalDeck.Core.Tests.Sessions;

public sealed class W31LjStartAgainTests
{
  [Theory]
  [InlineData(false)]
  [InlineData(true)]
  public async Task Restart_keeps_the_session_slot_and_final_screen_but_never_replays_the_first_prompt(bool hasConversation)
  {
    var store = new MemoryState<SessionLedger>(); var processes = new Processes();
    var keeper = new SessionKeeper(store, processes, new Conversations(hasConversation));
    var definition = new SessionDefinition(Guid.NewGuid().ToString(), "claude", "C:/synthetic", "Work", InitialPrompt: "Synthetic first message");
    var before = await keeper.CreateAsync(definition);
    await keeper.AppendOutputAsync(definition.Id, "Final screen");
    await keeper.StopAsync(definition.Id, keeper.Instance);
    var after = await keeper.StartAgainAsync(definition.Id);
    Assert.Single(keeper.List()); Assert.Equal(before.Definition.Id, after.Definition.Id);
    Assert.NotEqual(before.CreationKey, after.CreationKey); Assert.NotEqual(before.Definition.ConversationId, after.Definition.ConversationId);
    Assert.Equal("Final screen", after.ReplayPrefix); Assert.Equal("Final screen", after.Replay);
    Assert.Null(after.Definition.InitialPrompt); Assert.False(after.Resume);
    Assert.Equal(hasConversation ? null : "Synthetic first message", after.RestartDraft);
    await keeper.RestoreWorkerReplayAsync(after.Definition.Id, after.CreationKey, "New run", false, null);
    Assert.Equal("Final screenNew run", keeper.Get(after.Definition.Id).Replay);
    await keeper.RestoreWorkerReplayAsync(after.Definition.Id, before.CreationKey, "Late old screen", true, 0);
    Assert.Equal("Final screenNew run", keeper.Get(after.Definition.Id).Replay);
  }

  [Fact]
  public async Task A_restored_first_message_waits_for_explicit_send_and_is_cleared_only_after_a_successful_write()
  {
    var store = new MemoryState<SessionLedger>(); var processes = new Processes();
    var keeper = new SessionKeeper(store, processes, new Conversations(false));
    var before = await keeper.CreateAsync(new(Guid.NewGuid().ToString(), "claude", "C:/synthetic", "Work", InitialPrompt: "Kept message"));
    await keeper.StopAsync(before.Definition.Id, keeper.Instance);
    var after = await keeper.StartAgainAsync(before.Definition.Id);
    Assert.Empty(processes.Inputs); Assert.Equal("Kept message", after.RestartDraft);
    processes.FailWrite = true;
    await Assert.ThrowsAsync<IOException>(() => keeper.WriteAsync(after.Definition.Id, keeper.Instance, Encoding.UTF8.GetBytes("Edited kept message\r"), clearRestartDraft: true).AsTask());
    Assert.Equal("Kept message", keeper.Get(after.Definition.Id).RestartDraft);
    processes.FailWrite = false;
    await keeper.WriteAsync(after.Definition.Id, keeper.Instance, Encoding.UTF8.GetBytes("Edited kept message\r"), clearRestartDraft: true);
    Assert.Null(keeper.Get(after.Definition.Id).RestartDraft); Assert.Single(processes.Inputs);
    Assert.Null(new SessionKeeper(store, processes).Get(after.Definition.Id).RestartDraft);
  }

  [Fact]
  public async Task A_live_or_uncertain_old_run_cannot_be_duplicated()
  {
    var store = new MemoryState<SessionLedger>(); var processes = new Processes(); var keeper = new SessionKeeper(store, processes);
    var row = await keeper.CreateAsync(new(Guid.NewGuid().ToString(), "shell", "C:/synthetic", "Work"));
    await Assert.ThrowsAsync<InvalidOperationException>(() => keeper.StartAgainAsync(row.Definition.Id).AsTask());
    await keeper.StopAsync(row.Definition.Id, keeper.Instance);
    processes.Uncertain = true;
    await Assert.ThrowsAsync<IOException>(() => keeper.StartAgainAsync(row.Definition.Id).AsTask());
    Assert.Equal(1, processes.Starts);
  }

  private sealed class Conversations(bool available) : IConversationFiles
  {
    public bool CanResume(SessionDefinition definition) => available;
    public string FindConversation(SessionRecord session) => throw new NotSupportedException();
    public void Validate(SessionDefinition source, SessionDefinition destination) => throw new NotSupportedException();
    public void Copy(SessionDefinition source, SessionDefinition destination) => throw new NotSupportedException();
  }
  private sealed class Processes : ISessionProcessKeeper
  {
    private readonly HashSet<string> live = [];
    public int Starts { get; private set; }
    public bool Uncertain { get; set; }
    public bool FailWrite { get; set; }
    public List<string> Inputs { get; } = [];
    public ValueTask<ProcessObservation> ObserveAsync(SessionRecord row, CancellationToken ct) => ValueTask.FromResult(
      new ProcessObservation(Uncertain ? ProcessPresence.Unknown : live.Contains(row.CreationKey) ? ProcessPresence.Live : ProcessPresence.Dead, row.CreationKey));
    public ValueTask<ProcessObservation> EnsureAsync(SessionRecord row, bool resume, CancellationToken ct)
    { live.Add(row.CreationKey); Starts++; return ValueTask.FromResult(new ProcessObservation(ProcessPresence.Live, row.CreationKey)); }
    public ValueTask QuitAsync(string lease, CancellationToken ct) { live.Remove(lease); return ValueTask.CompletedTask; }
    public ValueTask WriteAsync(string lease, ReadOnlyMemory<byte> bytes, CancellationToken ct)
    { if (FailWrite) throw new IOException("Synthetic send failure"); Inputs.Add(Encoding.UTF8.GetString(bytes.Span)); return ValueTask.CompletedTask; }
    public ValueTask ResizeAsync(string lease, TerminalSize size, CancellationToken ct) => ValueTask.CompletedTask;
  }
}
