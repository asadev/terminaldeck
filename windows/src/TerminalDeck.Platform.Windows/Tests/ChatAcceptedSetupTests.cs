using System.Diagnostics;
using System.IO.Pipes;
using System.Reflection;
using System.Text.Json;
using TerminalDeck.Core.Chats;
using TerminalDeck.Core.Platform;
using TerminalDeck.Core.Sessions;
using TerminalDeck.Core.Storage;
using TerminalDeck.Core.Tests;
using TerminalDeck.Platform.Windows.Chats;

namespace TerminalDeck.Platform.Windows.Tests;

public sealed class ChatAcceptedSetupTests
{
  [Fact]
  public async Task SetupBeyondBothFormerLimitsDeliversOnceEvenAfterTheCallerDisconnects()
  {
    await using var f = new Fixture(delay: 66);
    await f.StartAsync();
    var timer = Stopwatch.StartNew();
    var (pipe, serving) = await f.SendAsync();
    await Task.Delay(TimeSpan.FromSeconds(61));
    await pipe.DisposeAsync(); // The original caller has gone; the worker owns setup.
    await serving.WaitAsync(TimeSpan.FromSeconds(20));
    Assert.True(timer.Elapsed >= TimeSpan.FromSeconds(60));

    var saved = f.Journal();
    Assert.Equal(ChatMessageState.Sent, Assert.Single(saved.Receipts).Delivery.State);
    Assert.Single(saved.Signals, s => s.Kind == "accepted" && s.ClientId == f.Message.ClientId);
    Assert.DoesNotContain(saved.Signals, s => s.Kind == "error");
    var reply = await f.SendAndReadAsync(); // Reconcile the same durable id; no second send.
    Assert.Equal(ChatMessageState.Sent, reply.Delivery?.State);
    Assert.Single(File.ReadAllLines(f.Writes));
    Assert.Single(f.Journal().Receipts);
  }

  [Fact]
  public async Task ARealSetupFailureHasOneSavedErrorAndNeverSendsTheMessage()
  {
    await using var f = new Fixture(delay: 1, fail: true);
    await f.StartAsync();
    var first = await f.SendAndReadAsync();
    Assert.Equal(ChatMessageState.Uncertain, first.Delivery?.State);
    var again = await f.SendAndReadAsync();
    Assert.Equal(first.Delivery, again.Delivery);
    var saved = f.Journal();
    Assert.Single(saved.Receipts);
    Assert.Equal(f.Message.ClientId, Assert.Single(saved.Signals, s => s.Kind == "error").ClientId);
    Assert.DoesNotContain(saved.Signals, s => s.Kind == "accepted");
    Assert.False(File.Exists(f.Writes));
  }

  // Windows refuses to replace a file that somebody reads at that moment: the chat waits for it instead of ending.
  [Fact]
  public async Task AReaderOfTheSavedChatDoesNotEndIt()
  {
    await using var f = new Fixture(delay: 1);
    await f.StartAsync();
    var sending = f.SendAndReadAsync(); var reads = 0;
    while (!sending.IsCompleted)
    {
      try { using var reading = f.OpenJournal(); reads++; await Task.Delay(100); } catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) { }
      await Task.Delay(70);
    }
    Assert.Equal(ChatMessageState.Sent, (await sending).Delivery?.State); Assert.True(reads > 0);
  }

  // Exercise the actual worker handler and redirected CLI on this Mac. Only
  // bootstrap (Windows DPAPI/ACLs and installed provider discovery) is bypassed.
  private sealed class Fixture : IAsyncDisposable
  {
    private readonly string folder = Path.Combine(Path.GetTempPath(), "td-accepted-setup-" + Guid.NewGuid().ToString("N"));
    private readonly AppDataRoot root;
    private readonly ChatPipeWorker worker;
    private readonly ChatRecord chat;
    private readonly ChatCliConnection cli;
    private readonly CancellationTokenSource lifetime = new(TimeSpan.FromSeconds(100));
    private readonly string secret = Convert.ToBase64String(new byte[32]);
    private static readonly BindingFlags Private = BindingFlags.Instance | BindingFlags.NonPublic;
    public string Writes => Path.Combine(folder, "writes.jsonl");
    public ChatMessage Message { get; } = new(Guid.NewGuid().ToString(), "The original handover", []);
    public Fixture(int delay = 0, bool fail = false)
    {
      Directory.CreateDirectory(folder); root = AppDataRoot.Explicit(folder);
      Directory.CreateDirectory(ChatWorkerPaths.DirectoryFor(root));
      chat = new(1, new(Guid.NewGuid().ToString(), "codex", folder, "Synthetic", Guid.NewGuid().ToString("N"), Guid.NewGuid().ToString("N"), new()), Guid.NewGuid().ToString("N"), [], []);
      worker = new(root, new(chat, folder, true), new byte[32]);
      var script = Path.Combine(folder, "setup.py");
      File.WriteAllText(script, """
        import sys,json,time
        for line in sys.stdin:
          value=json.loads(line)
          method=value.get('method')
          if method=='initialize':
            time.sleep(int(sys.argv[1]))
            if sys.argv[2]=='fail':
              print(json.dumps({'id':'hello','error':{'message':'Synthetic setup failed'}}),flush=True)
            else:
              print(json.dumps({'id':'hello','result':{}}),flush=True)
          elif method=='thread/start':
            print(json.dumps({'id':'session','result':{'thread':{'id':'synthetic-thread'}}}),flush=True)
          elif method=='turn/start':
            with open(sys.argv[3],'a',encoding='utf-8') as saved: saved.write(line)
            print(json.dumps({'method':'turn/completed','params':{'threadId':'synthetic-thread','turn':{'id':'turn','status':'completed'}}}),flush=True)
        """);
      var launch = new ProcessLaunch(TestPython.Executable, ["-u", script, delay.ToString(), fail ? "fail" : "ready", Writes], TestPython.Environment(), folder);
      cli = new(chat, new ChatHistory(root), launch, signal => (ValueTask)(typeof(ChatPipeWorker).GetMethod("ReceiveAsync", Private)!.Invoke(worker, [signal])!), true);
      typeof(ChatPipeWorker).GetField("connection", Private)!.SetValue(worker, cli);
    }
    public ValueTask StartAsync() => cli.StartAsync(lifetime.Token);
    public async Task<(NamedPipeClientStream Pipe, Task Serving)> SendAsync()
    {
      var name = "td" + Guid.NewGuid().ToString("N")[..12];
      var server = new NamedPipeServerStream(name, PipeDirection.InOut, 1, PipeTransmissionMode.Byte, PipeOptions.Asynchronous);
      var connected = server.WaitForConnectionAsync(lifetime.Token);
      var pipe = new NamedPipeClientStream(".", name, PipeDirection.InOut, PipeOptions.Asynchronous);
      await pipe.ConnectAsync(lifetime.Token); await connected;
      var serving = (Task)typeof(ChatPipeWorker).GetMethod("ServeAsync", Private)!.Invoke(worker, [server, lifetime.Token])!;
      await KeeperWire.WriteAsync(pipe, new ChatWorkerRequest { Secret = secret, Key = chat.CreationKey, Operation = "send", Message = Message }, cancellationToken: lifetime.Token);
      return (pipe, serving);
    }
    public async Task<ChatWorkerReply> SendAndReadAsync()
    {
      var (pipe, serving) = await SendAsync();
      await using (pipe)
      {
        var reply = await KeeperWire.ReadAsync<ChatWorkerReply>(pipe, true, lifetime.Token);
        await serving; return reply;
      }
    }
    // As the app reads it (WindowsChatProcessKeeper).
    public FileStream OpenJournal() => new(ChatWorkerPaths.FileFor(root, chat.CreationKey, ".journal.json"), FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
    public ChatWorkerJournal Journal()
    {
      using var stream = OpenJournal();
      return JsonSerializer.Deserialize<ChatWorkerJournal>(stream)!;
    }
    public async ValueTask DisposeAsync()
    {
      lifetime.Cancel(); await cli.DisposeAsync(); lifetime.Dispose();
      Directory.Delete(folder, true);
    }
  }
}
