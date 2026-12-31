using System.Text.Json;
using System.Text.Json.Nodes;
using System.Security.Cryptography;
using System.Text;
using TerminalDeck.Core.Chats;
using TerminalDeck.Core.Mcp;
using TerminalDeck.Core.Sessions;

namespace TerminalDeck.Core.Remote;

// Session rows and chat conversations in the shapes the phones read from a Mac
// (BackendRemoteHost.sessionValue, BackendPhoneChats): one place, so the
// welcome, `list`, `sessions` pushes and `created` can never disagree.
public static class PhoneSessionRows
{
  public const int MaximumRows = 200;

  // Match the desktop: both the current Hoot worker and every earlier turn's
  // backing worker belong to Hoot's page, never the ordinary sessions list.
  public static IReadOnlyList<ChatRecord> OrdinaryChats(IEnumerable<ChatRecord> chats, IEnumerable<string?> turnChatIds, string? currentChatId)
  {
    var backing = turnChatIds.Append(currentChatId).OfType<string>().ToHashSet(StringComparer.Ordinal);
    return chats.Where(chat => !backing.Contains(chat.Definition.Id)).ToArray();
  }

  // The phones treat "waiting" and "input" as "Needs you". A terminal on this
  // PC has no reader that can tell it is asking something, so it is never sent
  // as waiting: it is working while its output moves, else idle.
  public static string TerminalStatus(SessionRecord session, bool working) => session.State switch
  {
    SessionState.Exited => "exited",
    SessionState.Running when working => "working",
    _ => "idle"
  };

  // A chat waits for the person only when an approval is open or it hit a problem it cannot pass alone.
  public static string ChatStatus(ChatRecord chat)
  {
    if (chat.Ended) return "exited";
    if (chat.Problem is not null || ChatProjection.Rows(chat).Any(r => r.Kind == "approval" && r.Waiting)) return "waiting";
    return chat.Busy || chat.Stopping ? "working" : "idle";
  }

  public static JsonObject Terminal(SessionRecord session, bool working, long? lastActivity = null, string? observedStatus = null) => new()
  {
    ["id"] = session.Definition.Id, ["title"] = Title(session.Definition.Title, session.Definition.Provider), ["cwd"] = session.Definition.Cwd,
    ["provider"] = session.Definition.Provider, ["status"] = session.State == SessionState.Running ? observedStatus ?? TerminalStatus(session, working) : TerminalStatus(session, working),
    ["exitCode"] = session.State == SessionState.Exited ? session.ExitCode ?? 0 : null,
    ["lastActivityAt"] = Math.Max(lastActivity ?? 0, session.CreatedAt)
  };

  public static JsonObject Chat(ChatRecord chat) => new()
  {
    ["id"] = chat.Definition.Id, ["title"] = Title(chat.Definition.Title, chat.Definition.Provider), ["cwd"] = chat.Definition.Cwd,
    ["provider"] = chat.Definition.Provider, ["status"] = ChatStatus(chat), ["exitCode"] = chat.Ended ? 0 : null,
    ["lastActivityAt"] = chat.Events.LastOrDefault()?.At.ToUnixTimeMilliseconds() ?? 0, ["chat"] = true
  };

  private static string Title(string title, string provider) => title.Length > 0 ? title : provider;

  // Newest activity first is the phone's own sort; the cap keeps a sessions frame under the 64 KiB message limit.
  public static JsonArray Bounded(IEnumerable<JsonObject> rows)
  {
    var list = new JsonArray(); var bytes = 2;
    foreach (var row in rows.OrderByDescending(r => r["lastActivityAt"]?.GetValue<long>() ?? 0).Take(MaximumRows))
    {
      var size = JsonSerializer.SerializeToUtf8Bytes(row).Length + 1;
      if (bytes + size > PhoneWire.MaximumMessageBytes - 1024) break;
      bytes += size; list.Add(row);
    }
    return list;
  }

  // The phone's permission words (ChatWords.permissionModes) and this PC's modes.
  public static string PermissionWord(AiPermissionMode mode) => mode switch
  {
    AiPermissionMode.Ask => "ask", AiPermissionMode.Plan => "plan", AiPermissionMode.Bypass => "bypass", _ => "changes"
  };
  public static AiPermissionMode? PermissionMode(string? word, string provider) => word switch
  {
    "ask" => AiPermissionMode.Ask, "plan" => AiPermissionMode.Plan, "bypass" => AiPermissionMode.Bypass,
    "changes" => ChatPermissionModes.Supported(provider).Contains(AiPermissionMode.AcceptEdits) ? AiPermissionMode.AcceptEdits : AiPermissionMode.Auto,
    _ => null
  };

  // One chat as the phone's chats.events page (the Hoot event stream's version-1 shape):
  // a whole page from `before` back (null: the newest), bounded under the message limit.
  public static byte[] ChatEvents(ChatRecord chat, int? before = null)
  {
    var id = chat.Definition.Id; var provider = chat.Definition.Provider;
    var rows = ChatProjection.Rows(chat).Where(r => r.Kind != "reasoning").ToList();
    // The phones finish a "message" snapshot and discard older pages with an
    // already-shown message id. Each bounded continuation therefore needs its
    // own stable identity, including across pages. The source identity is kept
    // in the value; no phone has to join deltas across a page boundary.
    const long stride = 1_000_000;
    long extra = rows.Count + 1;
    var all = new List<JsonObject>();
    var at = chat.Events.LastOrDefault()?.At.ToUnixTimeMilliseconds() ?? 0;
    for (var i = 0; i < rows.Count; i++)
    {
      var row = rows[i];
      // This is a reset snapshot. Phones sort by sequence; the latest raw
      // delta must not move an existing row behind a tool that followed it.
      var sequence = (i + 1) * stride;
      if (row.Kind != "approval" || row.Waiting)
      {
        var text = row.Kind == "tool" ? row.Output : row.Text;
        var offset = 0; var part = 0;
        do
        {
          var length = Math.Min(4000, text.Length - offset);
          if (length > 0 && offset + length < text.Length && char.IsHighSurrogate(text[offset + length - 1])) length--;
          var partId = part == 0 ? row.Id : "part:" + Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(Key(row)))) + ":" + part;
          // Continuations of an approval are readable context, never another
          // approval button or an invented permission request.
          var value = row.Kind == "approval" && part > 0 ? new JsonObject() : Value(row);
          value["text"] = text.Substring(offset, length); value["sourceMessageId"] = Identity(row.Id);
          if (row.Kind == "tool") value["toolId"] = Identity(partId);
          all.Add(Event(id, provider, sequence + part, at, row.Kind == "approval" && part > 0 ? "message" : Kind(row), partId, value));
          offset += length; part++;
        } while (offset < text.Length);
      }
      else all.Add(Event(id, provider, sequence, at, Kind(row), row.Id, Value(row)));
    }
    var end = Math.Clamp(before ?? all.Count, 0, all.Count); var first = end;
    var events = new JsonArray();
    if (before is null && !chat.Busy && !chat.Stopping && rows.Count > 0 && rows[^1].Kind != "user")
      events.Add(Event(id, provider, extra * stride - 1, at, "completed", "complete:" + Identity(rows[^1].Id), new JsonObject { ["text"] = "" }));
    var page = new JsonObject
    {
      ["t"] = "chats.events", ["id"] = id, ["busy"] = chat.Busy, ["conversationId"] = id, ["reset"] = before is null, ["older"] = before is not null,
      ["first"] = first, ["total"] = all.Count, ["events"] = events
    };
    var size = JsonSerializer.SerializeToUtf8Bytes(page).Length;
    // Count each candidate once instead of repeatedly serializing a huge page
    // while dropping its oldest row. Long-message paging stays linear.
    while (first > 0 && events.Count < 500)
    {
      var candidate = all[first - 1];
      var added = JsonSerializer.SerializeToUtf8Bytes(candidate).Length + 1;
      if (size + added > PhoneWire.MaximumMessageBytes - 512) break;
      events.Insert(0, candidate.DeepClone()); size += added; first--;
    }
    page["first"] = first;
    return JsonSerializer.SerializeToUtf8Bytes(page);
  }

  private static JsonObject Event(string conversation, string provider, long sequence, long at, string kind, string messageId, JsonObject value) => new()
  {
    ["version"] = 1, ["id"] = conversation + ":" + sequence, ["sequence"] = sequence, ["conversationId"] = conversation, ["turnId"] = "",
    ["provider"] = provider, ["kind"] = kind, ["messageId"] = Identity(messageId), ["at"] = at, ["value"] = value
  };

  private static string Identity(string id) => Encoding.UTF8.GetByteCount(id) <= 480 ? id : "message:" + Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(id)));

  private static string Kind(ChatRow row) => row.Kind switch
  {
    "user" => "user", "assistant" => "message", "tool" => row.Waiting ? "toolCall" : "toolResult",
    "approval" => row.Waiting ? "approval" : "approvalResolved", "error" => "error", "status" => "interrupted", _ => "message"
  };

  private static JsonObject Value(ChatRow row) => row.Kind switch
  {
    "tool" => new JsonObject { ["text"] = Clip(row.Output, 6000), ["name"] = Clip(row.Text, 200), ["input"] = Clip(row.Input, 2000), ["toolId"] = Clip(row.Id, 500),
      ["status"] = row.Status is "failed" or "Failed" ? "failed" : row.Waiting ? "running" : "done" },
    "approval" => new JsonObject { ["text"] = Clip(row.Text, 6000), ["requestId"] = Clip(row.Id, 500), ["input"] = Clip(row.Details, 2000) },
    "error" => new JsonObject { ["text"] = Clip(row.Text, 6000), ["isError"] = true, ["status"] = "failed" },
    _ => new JsonObject { ["text"] = Clip(row.Text, 6000) }
  };

  private static string Key(ChatRow row) => (row.Kind == "reasoning" ? "reasoningDelta" : row.Kind) + ":" + row.Id;

  private static string Clip(string? value, int limit) => value is null ? "" : value.Length <= limit ? value : value[..limit] + "\n[Read the rest on the computer.]";
}
