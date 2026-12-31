using System.Globalization;

namespace TerminalDeck.Core.Cloud;

public sealed record CloudSpaceNames(string List, ulong Through, ulong From, IReadOnlyList<string> Packs)
{
  public const ulong Page = 4096;
  public CloudJson ToJson() => CloudJson.Obj(("state", CloudJson.From("level")), ("list", CloudJson.From(List)),
    ("through", CloudJson.From(Through.ToString(CultureInfo.InvariantCulture))), ("from", CloudJson.From(From.ToString(CultureInfo.InvariantCulture))),
    ("packs", CloudJson.Arr(Packs.Select(CloudJson.From))));

  public static IEnumerable<CloudSpaceNames> Pages(IReadOnlyList<ulong> names, ulong through, string list)
  {
    var sorted = names.Where(seq => seq > 0 && seq <= through).Distinct().Order().ToArray();
    for (ulong from = 1; from <= through;)
    {
      var upTo = through - from < Page ? through : from + Page - 1;
      yield return At(sorted, through, list, from);
      if (upTo == through) yield break;
      from = upTo + 1;
    }
  }

  internal static CloudSpaceNames At(ulong[] sorted, ulong through, string list, ulong from)
  {
    var upTo = through - from < Page ? through : from + Page - 1;
    var index = Array.BinarySearch(sorted, from); if (index < 0) index = ~index;
    var ranges = new List<string>();
    while (index < sorted.Length && sorted[index] <= upTo)
    {
      var first = sorted[index]; var last = first;
      while (index + 1 < sorted.Length && sorted[index + 1] == last + 1 && sorted[index + 1] <= upTo) last = sorted[++index];
      ranges.Add(first == last ? first.ToString(CultureInfo.InvariantCulture) : first.ToString(CultureInfo.InvariantCulture) + "-" + last.ToString(CultureInfo.InvariantCulture));
      index++;
    }
    return new(list, through, from, ranges);
  }
}

public sealed record CloudSpaceAnswer(ulong? Next, int Named, int Refused);

public sealed partial class CloudFeedClient
{
  public async Task<CloudSpaceAnswer> NameSpaceAsync(CloudSpaceNames? page, int waiting, CancellationToken ct)
  {
    var body = page is not null ? page.ToJson() : waiting > 0
      ? CloudJson.Obj(("state", CloudJson.From("waiting")), ("waiting", CloudJson.From(waiting))) : throw new CloudFailure("invalid_request");
    var answer = Object(await CallAsync("POST", "/space/may-go", body, null, false, ct));
    var named = Integer(answer, "named"); var refused = Integer(answer, "refused");
    if (named is < 0 or > 4096 || refused is < 0 or > 4096 || answer["next"] is not CloudJson.Null && answer["next"]?.AsString is null) throw new CloudFailure("invalid_response");
    return new(answer["next"]?.AsString is not null ? Seq(answer, "next") : null, (int)named, (int)refused);
  }
}
