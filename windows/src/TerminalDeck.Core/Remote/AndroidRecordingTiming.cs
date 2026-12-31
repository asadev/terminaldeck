using System.Buffers.Binary;
using System.Text;

namespace TerminalDeck.Core.Remote;

// screenrecord can copy a long idle interval into the final sample (or give its
// only frame no duration). Correct the terminal sample, without touching media.
public static class AndroidRecordingTiming
{
  // Rewriting is optional. Validate the original independently, and never let a
  // rewriter mutate the only copy that Stop can save.
  public static byte[] FinishOrOriginal(byte[] mp4, TimeSpan elapsed, Func<byte[], TimeSpan, byte[]>? rewrite = null)
  {
    if (!UsableOriginal(mp4)) throw new PhoneRefusal("unavailable", "Android did not finish a usable video. The recording is kept so saving can be retried.");
    try { return (rewrite ?? Finish)(mp4.ToArray(), elapsed); }
    catch (Exception error) when (error is PhoneRefusal or IOException or InvalidOperationException or ArgumentException or OverflowException)
    {
      System.Diagnostics.Trace.WriteLine("Android recording: optional timing rewrite failed (" + error.GetType().Name + "); saving the verified original.");
      return mp4;
    }
  }

  public static bool UsableOriginal(byte[] mp4)
  {
    try {
      if (mp4.Length is < 32 or > 32_000_000) return false;
      var budget = 10000; var boxes = Parse(mp4, 0, ref budget);
      var format = Only(boxes, "ftyp");
      if (format.Data.Length < 8 || boxes.Any(b => b.Type is "moof" or "mfra")) return false;
      var movie = Only(boxes, "moov");
      var mediaRanges = new List<(ulong Start, ulong End)>(); ulong offset = 0;
      foreach (var box in boxes) {
        if (box.Type == "mdat" && box.Data.Length > 0) mediaRanges.Add((offset + (ulong)box.Header, offset + (ulong)box.Size));
        offset += (ulong)box.Size;
      }
      if (mediaRanges.Count == 0 || movie.Children is null) return false;
      foreach (var track in movie.Children.Where(b => b.Type == "trak")) {
        var media = Child(track, "mdia"); var handler = Child(media, "hdlr");
        Need(handler.Data, 8, 4);
        if (Encoding.ASCII.GetString(handler.Data, 8, 4) != "vide") continue;
        var tables = Child(Child(media, "minf"), "stbl").Children ?? throw Refuse();
        var descriptions = Only(tables, "stsd").Data;
        if (Get32(descriptions, 4) == 0) return false;
        Need(descriptions, 8, 8);
        if (Encoding.ASCII.GetString(descriptions, 12, 4) is not ("avc1" or "avc3" or "hvc1" or "hev1" or "mp4v")) return false;
        var sizes = Only(tables, "stsz").Data; var uniform = Get32(sizes, 4); var count = Get32(sizes, 8);
        if (count is 0 or > 1_000_000 || sizes.Length != checked(12L + (uniform == 0 ? count * 4L : 0))) return false;
        var chunks = tables.FirstOrDefault(b => b.Type == "stco") ?? Only(tables, "co64");
        var chunkCount = Get32(chunks.Data, 4); var stride = chunks.Type == "co64" ? 8 : 4;
        if (chunkCount == 0 || chunks.Data.Length != checked(8L + chunkCount * (long)stride)) return false;
        var map = Only(tables, "stsc").Data; var entries = Get32(map, 4);
        if (entries == 0 || map.Length != checked(8L + entries * 12L) || Get32(map, 8) != 1) return false;
        uint sample = 0, entry = 0;
        for (uint chunk = 1; chunk <= chunkCount; chunk++) {
          while (entry + 1 < entries && Get32(map, checked(8 + (int)(entry + 1) * 12)) <= chunk) entry++;
          var perChunk = Get32(map, checked(12 + (int)entry * 12));
          var description = Get32(map, checked(16 + (int)entry * 12));
          if (perChunk == 0 || perChunk > count - sample || description == 0 || description > Get32(descriptions, 4)) return false;
          var at = checked(8 + (int)(chunk - 1) * stride);
          ulong start = stride == 8 ? BinaryPrimitives.ReadUInt64BigEndian(chunks.Data.AsSpan(at, 8)) : Get32(chunks.Data, at);
          ulong length = 0;
          for (uint n = 0; n < perChunk; n++, sample++) {
            var size = uniform != 0 ? uniform : Get32(sizes, checked(12 + (int)sample * 4));
            if (size == 0) return false;
            length = checked(length + size);
          }
          if (!mediaRanges.Any(r => start >= r.Start && start <= r.End && length <= r.End - start)) return false;
        }
        if (sample != count) return false;
        var time = Only(tables, "stts").Data; var runs = Get32(time, 4); ulong timedSamples = 0;
        if (runs == 0 || time.Length != checked(8L + runs * 8L)) return false;
        for (var run = 0; run < runs; run++) timedSamples += Get32(time, checked(8 + run * 8));
        return timedSamples == count;
      }
      return false;
    }
    catch (Exception error) when (error is PhoneRefusal or ArgumentException or OverflowException or InvalidOperationException) { return false; }
  }
  private sealed class Box(string type, byte[] data, List<Box>? children, int header)
  {
    public string Type { get; } = type;
    public byte[] Data { get; set; } = data;
    public List<Box>? Children { get; } = children;
    public int Header { get; } = header;
    public int Size => checked(Header + (Children?.Sum(b => b.Size) ?? Data.Length));
    public byte[] Encode()
    {
      var result = new byte[Size]; Encoding.ASCII.GetBytes(Type).CopyTo(result, 4);
      if (Header == 16) { Put32(result, 0, 1); BinaryPrimitives.WriteUInt64BigEndian(result.AsSpan(8), (ulong)Size); }
      else Put32(result, 0, checked((uint)Size));
      if (Children is null) Data.CopyTo(result, Header);
      else { var offset = Header; foreach (var child in Children) { var bytes = child.Encode(); bytes.CopyTo(result, offset); offset += bytes.Length; } }
      return result;
    }
  }
  private static PhoneRefusal Refuse() => new("unavailable", "Android returned an unsupported or incomplete recording timeline. The recording is kept so saving can be retried.");
  public static byte[] Finish(byte[] mp4, TimeSpan captureElapsed)
  {
    try {
      if (mp4.Length > 32_000_000 || captureElapsed < TimeSpan.Zero) throw Refuse();
      var budget = 10000; var boxes = Parse(mp4, 0, ref budget);
      if (boxes.Any(b => b.Type is "moof" or "mfra") || !boxes.Any(b => b.Type == "mdat")) throw Refuse();
      var movie = Only(boxes, "moov"); var originalSize = movie.Size;
      if (movie.Children is not { } movieChildren || movieChildren.Any(b => b.Type == "mvex")) throw Refuse();
      var movieHeader = Only(movieChildren, "mvhd"); var movieScale = Scale(movieHeader);
      var tracks = movieChildren.Where(b => b.Type == "trak").ToArray();
      if (tracks.Length is < 1 or > 8) throw Refuse();
      var video = false; ulong longest = 0;
      foreach (var track in tracks) {
        var media = Child(track, "mdia"); var handler = Child(media, "hdlr");
        Need(handler.Data, 8, 4); var kind = Encoding.ASCII.GetString(handler.Data, 8, 4);
        if (kind is not ("vide" or "meta")) throw Refuse();
        video |= kind == "vide";
        var mediaHeader = Child(media, "mdhd"); var mediaScale = Scale(mediaHeader);
        var samples = Child(Child(media, "minf"), "stbl");
        if (samples.Children is not { } tables || tables.Any(b => b.Type is "ctts" or "cslg")) throw Refuse();
        var duration = FixSamples(Only(tables, "stts"), captureElapsed, mediaScale);
        SetDuration(mediaHeader, duration);
        var movieDuration = ConvertTicks(duration, mediaScale, movieScale);
        SetDuration(Child(track, "tkhd"), movieDuration);
        if (track.Children?.FirstOrDefault(b => b.Type == "edts") is { } edits) FixEdits(Child(edits, "elst"), movieDuration);
        longest = Math.Max(longest, movieDuration);
      }
      if (!video) throw Refuse();
      SetDuration(movieHeader, longest);
      var growth = movie.Size - originalSize;
      var index = boxes.IndexOf(movie);
      if (growth > 0 && boxes.Skip(index + 1).Any(b => b.Type == "mdat")) {
        // Android sometimes puts moov in reserved padding before mdat. Consume
        // that padding rather than invalidating stco/co64 media byte offsets.
        var padding = boxes.Skip(index + 1).TakeWhile(b => b.Type != "mdat").FirstOrDefault(b => b.Type == "free" && b.Data.Length >= growth);
        if (padding is null) throw Refuse();
        padding.Data = padding.Data.AsSpan(0, padding.Data.Length - growth).ToArray();
      }
      var length = checked(boxes.Sum(b => b.Size));
      if (length > 32_001_024) throw Refuse();
      var output = new byte[length]; var at = 0;
      foreach (var box in boxes) { var bytes = box.Encode(); bytes.CopyTo(output, at); at += bytes.Length; }
      return output;
    }
    catch (Exception error) when (error is OverflowException or ArgumentOutOfRangeException) { throw Refuse(); }
  }
  private static List<Box> Parse(ReadOnlySpan<byte> bytes, int depth, ref int budget)
  {
    if (depth > 8) throw Refuse();
    var result = new List<Box>();
    while (bytes.Length > 0) {
      if (--budget < 0 || bytes.Length < 8) throw Refuse();
      var shortSize = BinaryPrimitives.ReadUInt32BigEndian(bytes); var header = shortSize == 1 ? 16 : 8;
      if (bytes.Length < header) throw Refuse();
      var size = shortSize == 1 ? BinaryPrimitives.ReadUInt64BigEndian(bytes[8..]) : shortSize == 0 ? (ulong)bytes.Length : shortSize;
      if (size < (ulong)header || size > (ulong)bytes.Length) throw Refuse();
      var type = Encoding.ASCII.GetString(bytes.Slice(4, 4)); var payload = bytes.Slice(header, (int)size - header);
      List<Box>? children = type is "moov" or "trak" or "mdia" or "minf" or "stbl" or "edts" ? Parse(payload, depth + 1, ref budget) : null;
      result.Add(new(type, children is null ? payload.ToArray() : [], children, header));
      bytes = bytes[(int)size..];
    }
    return result;
  }
  private static Box Only(IEnumerable<Box> boxes, string type)
  {
    var matches = boxes.Where(b => b.Type == type).Take(2).ToArray();
    return matches.Length == 1 ? matches[0] : throw Refuse();
  }
  private static Box Child(Box box, string type) => box.Children is { } children ? Only(children, type) : throw Refuse();
  private static void Need(byte[] bytes, int offset, int length) { if (offset < 0 || length < 0 || offset > bytes.Length - length) throw Refuse(); }
  private static uint Get32(byte[] bytes, int at) { Need(bytes, at, 4); return BinaryPrimitives.ReadUInt32BigEndian(bytes.AsSpan(at, 4)); }
  private static void Put32(byte[] bytes, int at, uint value) { Need(bytes, at, 4); BinaryPrimitives.WriteUInt32BigEndian(bytes.AsSpan(at, 4), value); }
  private static int Version(Box box) { Need(box.Data, 0, 4); return box.Data[0] is 0 or 1 ? box.Data[0] : throw Refuse(); }
  private static uint Scale(Box box)
  {
    var scale = Get32(box.Data, Version(box) == 1 ? 20 : 12); return scale > 0 ? scale : throw Refuse();
  }
  private static void SetDuration(Box box, ulong value)
  {
    var version = Version(box); var at = box.Type == "tkhd" ? version == 1 ? 28 : 20 : version == 1 ? 24 : 16;
    if (version == 0) Put32(box.Data, at, checked((uint)value));
    else { Need(box.Data, at, 8); BinaryPrimitives.WriteUInt64BigEndian(box.Data.AsSpan(at, 8), value); }
  }
  private static ulong ConvertTicks(ulong value, uint from, uint to) => checked((ulong)decimal.Round((decimal)value * to / from, 0, MidpointRounding.AwayFromZero));
  private static ulong FixSamples(Box table, TimeSpan elapsed, uint scale)
  {
    if (Version(table) != 0) throw Refuse();
    var entries = Get32(table.Data, 4);
    if (entries == 0 || table.Data.Length != checked(8 + (long)entries * 8)) throw Refuse();
    ulong total = 0;
    for (var i = 0; i < entries; i++) {
      var at = checked(8 + i * 8); var count = Get32(table.Data, at);
      if (count == 0) throw Refuse();
      total = checked(total + (ulong)count * Get32(table.Data, at + 4));
    }
    var last = table.Data.Length - 8; var lastCount = Get32(table.Data, last); var oldDelta = Get32(table.Data, last + 4);
    var lastDts = total - oldDelta;
    var target = checked((ulong)decimal.Round((decimal)elapsed.Ticks * scale / TimeSpan.TicksPerSecond, 0, MidpointRounding.AwayFromZero));
    var duration = Math.Max(target, checked(lastDts + 1)); var delta = checked((uint)(duration - lastDts));
    if (delta != oldDelta && lastCount > 1) {
      var data = new byte[checked(table.Data.Length + 8)]; table.Data.CopyTo(data, 0);
      Put32(data, 4, checked(entries + 1)); Put32(data, last, lastCount - 1);
      Put32(data, last + 8, 1); Put32(data, last + 12, delta); table.Data = data;
    }
    else Put32(table.Data, last + 4, delta);
    return duration;
  }
  private static void FixEdits(Box edits, ulong duration)
  {
    var version = Version(edits); var count = Get32(edits.Data, 4); var stride = version == 1 ? 20 : 12;
    if (count == 0 || edits.Data.Length != checked(8 + (long)count * stride)) throw Refuse();
    ulong previous = 0;
    for (var i = 0; i < count; i++) {
      var at = checked(8 + i * stride);
      if (Get32(edits.Data, at + stride - 4) != 0x10000) throw Refuse();
      if (i < count - 1) previous = checked(previous + (version == 1 ? BinaryPrimitives.ReadUInt64BigEndian(edits.Data.AsSpan(at, 8)) : Get32(edits.Data, at)));
    }
    if (duration <= previous) throw Refuse();
    var last = edits.Data.Length - stride;
    if (version == 0) Put32(edits.Data, last, checked((uint)(duration - previous)));
    else BinaryPrimitives.WriteUInt64BigEndian(edits.Data.AsSpan(last, 8), duration - previous);
  }
}
