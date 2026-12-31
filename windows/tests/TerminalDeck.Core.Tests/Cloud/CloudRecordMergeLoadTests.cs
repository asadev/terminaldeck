using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class CloudRecordMergeLoadTests
{
  [Fact]
  public void Unchanged_large_text_is_compared_without_making_canonical_copies()
  {
    var left = CloudJson.From(new string('x', 100_000));
    var right = CloudJson.From(new string('x', 100_000));
    Assert.True(CloudRecordJson.Same(CloudJson.From("warm"), CloudJson.From("warm")));
    var before = GC.GetAllocatedBytesForCurrentThread();
    var equal = CloudRecordJson.Same(left, right);
    var allocated = GC.GetAllocatedBytesForCurrentThread() - before;
    Assert.True(equal);
    Assert.True(allocated < 16_384, $"Unchanged text allocated {allocated} bytes.");
  }

  [Fact]
  public void The_shortcut_keeps_canonical_equality_and_invalid_value_rules()
  {
    var a = CloudJson.Parse("{\"title\":\"same\",\"nested\":[-0,true,{\"a\":1,\"b\":2}]}");
    var reordered = CloudJson.Parse("{\"nested\":[0,true,{\"b\":2,\"a\":1}],\"title\":\"same\"}");
    Assert.True(CloudRecordJson.Same(a, reordered));
    Assert.False(CloudRecordJson.Same(CloudJson.From("\u00e9"), CloudJson.From("e\u0301")));
    foreach (var invalid in new CloudJson[]
    {
      CloudJson.From(double.NaN), CloudJson.From(double.PositiveInfinity), CloudJson.From("\ud800"),
      CloudJson.Obj(("a", CloudJson.From(1)), ("a", CloudJson.From(1))),
      CloudJson.Obj(("\u00e9", CloudJson.From(1)), ("e\u0301", CloudJson.From(1)))
    }) Assert.False(CloudRecordJson.Same(invalid, invalid));
  }

  [Fact]
  public void A_versioned_field_table_keeps_its_classification_and_cached_order()
  {
    var classes = new Dictionary<string, CloudMergeClass> { ["z"] = CloudMergeClass.SharedField, ["a"] = new CloudMergeClass.Follows(new CloudMergeFollow.Touched()) };
    var introduced = new Dictionary<string, int> { ["z"] = 2 };
    var table = new CloudMergeTable("fixture", 2, classes, introduced);
    classes["z"] = CloudMergeClass.ThisDeviceField; introduced["z"] = 3;
    Assert.IsType<CloudMergeClass.Shared>(table.FieldClass("z"));
    Assert.Equal(2, table.Introduced["z"]);
    Assert.Equal(new[] { "a", "z" }, table.OrderedClasses.Select(c => c.Key));
    Assert.Contains("a", table.TouchedFields);
    Assert.Same(table.OrderedClasses, table.OrderedClasses);
  }
}
