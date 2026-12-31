using System.Runtime.CompilerServices;

// The hand-run proof programs under windows/tests reference the app itself and show its own pages.
[assembly: InternalsVisibleTo("TerminalDeck.Chat.Proof")]
[assembly: InternalsVisibleTo("TerminalDeck.Hoot.Proof")]
[assembly: InternalsVisibleTo("TerminalDeck.ProjectsAgents.Proof")]
[assembly: InternalsVisibleTo("TerminalDeck.Receiver.Proof")]
[assembly: InternalsVisibleTo("TerminalDeck.Servers.Proof")]
[assembly: InternalsVisibleTo("TerminalDeck.Tasks.Proof")]
[assembly: InternalsVisibleTo("TerminalDeck.W12.Chat.Proof")]
