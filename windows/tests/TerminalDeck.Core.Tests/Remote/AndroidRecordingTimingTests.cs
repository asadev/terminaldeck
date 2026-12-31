using System.Buffers.Binary;
using System.Text;
using TerminalDeck.Core.Remote;

namespace TerminalDeck.Core.Tests.Remote;

public sealed class AndroidRecordingTimingTests
{
  private static byte[] U(uint n) { var b = new byte[4]; BinaryPrimitives.WriteUInt32BigEndian(b, n); return b; }
  private static byte[] Cat(params byte[][] chunks) => chunks.SelectMany(b => b).ToArray();
  private static byte[] Atom(string type, params byte[][] chunks) { var payload = Cat(chunks); return Cat(U((uint)payload.Length + 8), Encoding.ASCII.GetBytes(type), payload); }
  private static byte[] Header(bool version, bool track = false, uint scale = 1000)
  {
    var b = new byte[version ? 40 : 28]; b[0] = version ? (byte)1 : (byte)0;
    if (!track) BinaryPrimitives.WriteUInt32BigEndian(b.AsSpan(version ? 20 : 12), scale);
    return b;
  }
  private static byte[] Movie(bool version, uint count, uint delta, bool front = false, bool edits = false, bool metadata = false)
  {
    var table = Atom("stts", new byte[4], U(1), U(count), U(delta));
    var handler = new byte[12]; Encoding.ASCII.GetBytes("vide").CopyTo(handler, 8);
    var edit = edits ? Atom("edts", Atom("elst", version ? new byte[] { 1, 0, 0, 0 } : new byte[4], U(1), version ? new byte[8] : U(999), version ? new byte[8] : U(0), U(0x10000))) : [];
    var video = Atom("trak", Atom("tkhd", Header(version, true)), edit,
      Atom("mdia", Atom("mdhd", Header(version)), Atom("hdlr", handler), Atom("minf", Atom("stbl", table))));
    var metaHandler = new byte[12]; Encoding.ASCII.GetBytes("meta").CopyTo(metaHandler, 8);
    var meta = metadata ? Atom("trak", Atom("tkhd", Header(version, true)), Atom("mdia", Atom("mdhd", Header(version, scale: 2000)), Atom("hdlr", metaHandler), Atom("minf", Atom("stbl", Atom("stts", new byte[4], U(1), U(1), U(0)))))) : [];
    var movie = Atom("moov", Atom("mvhd", Header(version)), video, meta, meta);
    var data = Atom("mdat", Encoding.ASCII.GetBytes("media bytes never change"));
    return front ? Cat(Atom("ftyp", new byte[8]), movie, Atom("free", new byte[40]), data) : Cat(Atom("ftyp", new byte[8]), data, movie);
  }
  private static int At(byte[] bytes, string type) => Encoding.Latin1.GetString(bytes).IndexOf(type, StringComparison.Ordinal) - 4;
  private static uint Read(byte[] bytes, int at) => BinaryPrimitives.ReadUInt32BigEndian(bytes.AsSpan(at, 4));
  [Theory] [InlineData(false)] [InlineData(true)]
  public void Idle_last_sample_ends_at_capture_elapsed_and_updates_all_header_versions(bool version)
  {
    var source = Movie(version, 2, 30000, edits: true);
    var result = AndroidRecordingTiming.Finish(source, TimeSpan.FromSeconds(31));
    var stts = At(result, "stts"); Assert.Equal(2u, Read(result, stts + 12));
    Assert.Equal(1u, Read(result, stts + 16)); Assert.Equal(30000u, Read(result, stts + 20));
    Assert.Equal(1u, Read(result, stts + 24)); Assert.Equal(1000u, Read(result, stts + 28));
    foreach (var type in new[] { "mvhd", "mdhd", "tkhd" }) {
      var offset = At(result, type) + 8 + (type == "tkhd" ? version ? 28 : 20 : version ? 24 : 16);
      var duration = version ? BinaryPrimitives.ReadUInt64BigEndian(result.AsSpan(offset, 8)) : Read(result, offset);
      Assert.Equal(31000ul, duration);
    }
    Assert.Equal(31000ul, version ? BinaryPrimitives.ReadUInt64BigEndian(result.AsSpan(At(result, "elst") + 16, 8)) : Read(result, At(result, "elst") + 16));
    Assert.Equal(source.AsSpan(At(source, "mdat"), (int)Read(source, At(source, "mdat"))).ToArray(), result.AsSpan(At(result, "mdat"), (int)Read(result, At(result, "mdat"))).ToArray());
  }
  [Fact] public void One_frame_has_positive_duration_and_the_staged_media_keeps_its_offset()
  {
    var source = Movie(false, 1, 0, front: true);
    var result = AndroidRecordingTiming.Finish(source, TimeSpan.FromSeconds(2));
    Assert.Equal(2000u, Read(result, At(result, "stts") + 20));
    Assert.Equal(At(source, "mdat"), At(result, "mdat"));
  }
  [Fact] public void Splitting_a_group_before_media_consumes_free_padding_instead_of_moving_media()
  {
    var source = Movie(false, 2, 30000, front: true);
    var result = AndroidRecordingTiming.Finish(source, TimeSpan.FromSeconds(31));
    Assert.Equal(Read(source, At(source, "moov")) + 8, Read(result, At(result, "moov")));
    Assert.Equal(At(source, "mdat"), At(result, "mdat"));
  }
  [Fact] public void A_zero_elapsed_single_frame_still_has_one_media_tick()
  {
    var result = AndroidRecordingTiming.Finish(Movie(false, 1, 0), TimeSpan.Zero);
    Assert.Equal(1u, Read(result, At(result, "stts") + 20));
  }
  [Fact] public void Malformed_input_is_refused_in_plain_words() => Assert.Throws<PhoneRefusal>(() => AndroidRecordingTiming.Finish([0, 1, 2], TimeSpan.FromSeconds(1)));
  [Fact] public void Metadata_tracks_use_their_own_timescale_and_end_with_the_video()
  {
    var result = AndroidRecordingTiming.Finish(Movie(false, 2, 30000, metadata: true), TimeSpan.FromSeconds(31));
    var text = Encoding.Latin1.GetString(result); var at = 0; var tracks = 0;
    while ((at = text.IndexOf("mdhd", at, StringComparison.Ordinal)) >= 0) {
      Assert.Equal(31, Read(result, at + 20) / (double)Read(result, at + 16)); tracks++; at += 4;
    }
    Assert.Equal(3, tracks);
  }
  [Fact] public void Version_one_durations_do_not_truncate_to_thirty_two_bits()
  {
    var result = AndroidRecordingTiming.Finish(Movie(true, 2, 3000000000, edits: true), TimeSpan.FromSeconds(5000000));
    Assert.Equal(5000000000ul, BinaryPrimitives.ReadUInt64BigEndian(result.AsSpan(At(result, "mvhd") + 32, 8)));
    Assert.Equal(5000000000ul, BinaryPrimitives.ReadUInt64BigEndian(result.AsSpan(At(result, "elst") + 16, 8)));
  }
  [Fact] public void Missing_padding_before_media_refuses_instead_of_moving_chunk_offsets()
  {
    var source = Movie(false, 2, 30000, front: true);
    Encoding.ASCII.GetBytes("skip").CopyTo(source, At(source, "free") + 4);
    Assert.Throws<PhoneRefusal>(() => AndroidRecordingTiming.Finish(source, TimeSpan.FromSeconds(31)));
  }

}
