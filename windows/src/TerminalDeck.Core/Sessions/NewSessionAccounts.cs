using TerminalDeck.Core.Accounts;

namespace TerminalDeck.Core.Sessions;

public sealed record NewSessionAccountChoices(IReadOnlyList<AccountProfile> Rows, IReadOnlyDictionary<string, string> Aliases)
{
  public string Canonical(string id) => Aliases.GetValueOrDefault(id) ?? id;
}

public static class NewSessionAccounts
{
  /// Fold only a confirmed subscription identity. API accounts and unknown logins remain independent choices.
  public static NewSessionAccountChoices Fold(IEnumerable<AccountProfile> accounts, string? preferred = null)
  {
    var rows = new List<AccountProfile>(); var aliases = new Dictionary<string, string>(StringComparer.Ordinal);
    foreach (var group in accounts.DistinctBy(a => a.Id).GroupBy(a => (a.Provider,
      Login: a.Authentication == AccountAuthentication.Subscription && !string.IsNullOrWhiteSpace(a.Email)
        ? "login:" + a.Email.Trim().ToLowerInvariant() : "account:" + a.Id)))
    {
      var canonical = group.OrderByDescending(a => a.Id == preferred).ThenByDescending(a => a.SignedIn).First();
      rows.Add(canonical); foreach (var account in group) aliases[account.Id] = canonical.Id;
    }
    return new(rows, aliases);
  }
}
