namespace TerminalDeck.Core.Accounts;

// Only a reason word and its time are kept with the account. Provider output, addresses and credentials are never kept here.
public sealed record AccountRefusal(string Reason, DateTimeOffset At);

public static class AccountRefusals
{
  public const string Plan = "Claude refused this account, usually because its plan has ended or a payment is due. Renew it with Claude under Settings › Billing, or choose another account.";
  public const string Credit = "This account has run out of credit. Add credit with its provider, or choose another account.";
  public const string SignIn = "This account’s sign-in is no longer accepted. Sign in again in Settings › Coding AIs, or choose another account.";

  public static string? Reason(string text)
  {
    if (text.Length >= 2_000) return null;
    if (text == Plan) return "plan";
    if (text == Credit) return "credit";
    if (text == SignIn || text == TerminalDeck.Core.Chats.ChatErrors.ApiKeyRefused) return "sign-in";
    var said = text.ToLowerInvariant().Replace('’', '\'');
    bool Has(params string[] words) => words.Any(said.Contains);
    if (Has("can't use your claude subscription", "plan has ended or a payment is past due")) return "plan";
    if (Has("credit balance", "billing hard limit", "insufficient_quota", "insufficient quota", "exceeded your current quota", "payment required", "out of credit")) return "credit";
    if (Has("/login", "oauth token", "invalid api key", "invalid x-api-key", "not logged in", "not signed in", "authentication", "unauthorized", "401")) return "sign-in";
    return null;
  }
  public static string? Line(string? reason) => reason switch { "plan" => Plan, "credit" => Credit, "sign-in" => SignIn, _ => null };

  // A temporary limit or an unrelated failure says nothing about the account's health. Only a completed good answer clears it.
  public static AccountRefusal? After(AccountRefusal? current, string? error, bool answered, DateTimeOffset at)
  {
    if (current is not null && at < current.At) return current;
    if (error is not null) return Reason(error) is { } reason ? new(reason, at) : current;
    return answered ? null : current;
  }
  // An AI in a terminal finished a turn (its own Stop report): with an answer in it, its account works. A turn the provider
  // refused ends as another report (StopFailure), or as an error text where the AI has no such report.
  public static bool Answered(string eventName, string? answer)
  {
    var said = answer?.Trim();
    return eventName is "Stop" or "AfterAgent" && !string.IsNullOrEmpty(said) && said != "[no response text]" && !said.StartsWith("API Error", StringComparison.Ordinal) && Reason(said) is null;
  }
  public static bool Ready(bool signedIn, AccountRefusal? refusal) => signedIn && refusal is null;
}
