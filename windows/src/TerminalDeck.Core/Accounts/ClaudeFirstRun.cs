using System.Text;
using System.Text.Json;

namespace TerminalDeck.Core.Accounts;

// Prepare only the app-managed account and the folder explicitly selected for
// this launch. Unrelated settings remain byte for byte, including large numbers.
public static class ClaudeFirstRun
{
  public const string Key = "hasCompletedOnboarding";
  public static string? Prepare(string home, string? selectedFolder = null, string theme = "dark", bool automatic = false)
  {
    if (!ManagedHome(home)) return null;
    if (theme is not ("light" or "dark")) throw new ArgumentException("Choose a light or dark terminal theme.");
    var folder = selectedFolder is null ? null : ProjectKey(selectedFolder);
    var config = UpdateFile(home, ".claude.json", bytes =>
    {
      var next = Set(bytes, [Key], "true"u8.ToArray());
      using (var document = JsonDocument.Parse(next))
        if (!document.RootElement.TryGetProperty("theme", out var saved) || saved.ValueKind != JsonValueKind.String || string.IsNullOrEmpty(saved.GetString()))
          next = Set(next, ["theme"], JsonSerializer.SerializeToUtf8Bytes(theme));
      if (folder is not null) next = Set(next, ["projects", folder, "hasTrustDialogAccepted"], "true"u8.ToArray());
      return next;
    });
    if (config is not (null or "created" or "updated")) return config;
    // A new account otherwise stops at Claude's own offer "Try the new fullscreen renderer?". As on the Mac, its classic
    // renderer is chosen only when nothing is saved yet. The person's explicit Automatic choice is consent to Claude's own
    // auto dialog too; that flag never changes Ask, Plan or any permission mode.
    var settings = UpdateFile(home, "settings.json", bytes =>
    {
      var next = bytes;
      using (var document = JsonDocument.Parse(next))
        if (document.RootElement.ValueKind == JsonValueKind.Object && !document.RootElement.TryGetProperty("tui", out _))
          next = Set(next, ["tui"], "\"default\""u8.ToArray());
      return automatic ? Set(next, ["skipAutoPermissionPrompt"], "true"u8.ToArray()) : next;
    });
    if (settings is null or "created" or "updated") return config ?? settings;
    if (automatic) return settings;
    System.Diagnostics.Trace.WriteLine("Claude first run: Claude may still offer its other renderer (" + settings + ").");
    return config;
  }

  // Claude normalizes the full cwd and uses forward slashes in projects keys.
  // Do not approve its git root, ancestors or any other selected account.
  public static string ProjectKey(string folder)
  {
    return TerminalDeck.Core.Projects.ProjectPaths.Normalize(folder).Replace('\\', '/').Normalize(NormalizationForm.FormC);
  }

  private static string? UpdateFile(string home, string name, Func<byte[], byte[]> change)
  {
    var file = Path.Combine(home, name);
    string? temporary = null;
    try
    {
      if (HasLink(home) || File.Exists(file) && (File.GetAttributes(file) & FileAttributes.ReparsePoint) != 0) return "unsafe-path";
      if (Directory.Exists(file + ".lock") || File.Exists(file + ".lock")) return "locked";
      if (!File.Exists(file))
      {
        Directory.CreateDirectory(home);
        var initial = change("{}"u8.ToArray());
        using var created = new FileStream(file, FileMode.CreateNew, FileAccess.Write, FileShare.None);
        if (!OperatingSystem.IsWindows()) File.SetUnixFileMode(file, UnixFileMode.UserRead | UnixFileMode.UserWrite);
        created.Write(initial); created.Flush(true);
        return "created";
      }
      var before = new FileInfo(file); var stamp = before.LastWriteTimeUtc; var size = before.Length;
      if (size > 32 * 1024 * 1024) return "unreadable";
      var bytes = File.ReadAllBytes(file);
      if (bytes.Length > 32 * 1024 * 1024) return "unreadable";
      var edited = change(bytes);
      if (edited.AsSpan().SequenceEqual(bytes)) return null;
      temporary = file + ".td-" + Guid.NewGuid().ToString("N");
      using (var output = new FileStream(temporary, FileMode.CreateNew, FileAccess.Write, FileShare.None)) { output.Write(edited); output.Flush(true); }
      if (!OperatingSystem.IsWindows()) File.SetUnixFileMode(temporary, File.GetUnixFileMode(file));
      before.Refresh();
      if (!before.Exists || before.LastWriteTimeUtc != stamp || before.Length != size || !File.ReadAllBytes(file).AsSpan().SequenceEqual(bytes) ||
          Directory.Exists(file + ".lock") || File.Exists(file + ".lock")) return "changed";
      // ReplaceFile preserves the existing Windows file's access rules.
      File.Replace(temporary, file, null); temporary = null;
      return "updated";
    }
    catch (JsonException) { return "unreadable"; }
    catch (Exception error) when (error is IOException or UnauthorizedAccessException or ArgumentException or NotSupportedException)
    { return "write-failed"; }
    finally
    {
      if (temporary is not null)
        try { File.Delete(temporary); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { System.Diagnostics.Trace.WriteLine("Claude first run: temporary-cleanup-failed"); }
    }
  }

  private static bool ManagedHome(string home)
  {
    if (!Path.IsPathFullyQualified(home)) return false;
    var folder = new DirectoryInfo(home);
    return folder.Name == "claude" && folder.Parent is { } account && account.Name != AccountHomes.ExistingLogin &&
      Guid.TryParseExact(account.Name, "N", out _) && account.Parent?.Name == "accounts";
  }
  private static bool HasLink(string home)
  {
    for (var folder = new DirectoryInfo(home); folder is not null; folder = folder.Parent)
      if (folder.Exists && (folder.Attributes & FileAttributes.ReparsePoint) != 0) return true;
    return false;
  }
  private static byte[] Set(byte[] bytes, string[] path, byte[] value, int level = 0)
  {
    using var document = JsonDocument.Parse(bytes);
    if (document.RootElement.ValueKind != JsonValueKind.Object) throw new JsonException();
    var reader = new Utf8JsonReader(bytes); int found = 0, members = 0; long start = 0, end = 0, close = 0;
    JsonTokenType kind = JsonTokenType.None;
    while (reader.Read())
    {
      if (reader.TokenType == JsonTokenType.PropertyName && reader.CurrentDepth == 1)
      {
        members++; var matches = reader.ValueTextEquals(path[level]);
        if (!reader.Read()) throw new JsonException();
        var first = reader.TokenStartIndex; var token = reader.TokenType;
        reader.Skip();
        if (matches)
        {
          if (++found > 1) throw new JsonException();
          start = first; end = reader.BytesConsumed; kind = token;
        }
      }
      else if (reader.TokenType == JsonTokenType.EndObject && reader.CurrentDepth == 0) close = reader.TokenStartIndex;
    }
    byte[] replacement = value;
    if (found == 1 && level + 1 < path.Length)
    {
      if (kind != JsonTokenType.StartObject) throw new JsonException();
      replacement = Set(bytes.AsSpan((int)start, (int)(end - start)).ToArray(), path, value, level + 1);
    }
    if (found == 0)
    {
      for (var index = path.Length - 1; index > level; index--)
        replacement = [.. "{"u8, .. JsonSerializer.SerializeToUtf8Bytes(path[index]), .. ":"u8, .. replacement, .. "}"u8];
      byte[] insertion = [.. Encoding.UTF8.GetBytes((members > 0 ? "," : "") + "\n  "), .. JsonSerializer.SerializeToUtf8Bytes(path[level]), .. ": "u8, .. replacement, .. "\n"u8];
      return [.. bytes.AsSpan(0, (int)close), .. insertion, .. bytes.AsSpan((int)close)];
    }
    if (bytes.AsSpan((int)start, (int)(end - start)).SequenceEqual(replacement)) return bytes;
    return [.. bytes.AsSpan(0, (int)start), .. replacement, .. bytes.AsSpan((int)end)];
  }
}
