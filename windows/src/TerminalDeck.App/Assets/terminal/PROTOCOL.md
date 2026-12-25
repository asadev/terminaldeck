# Terminal page bridge

WebView2 sends JSON objects with `chrome.webview.postMessage` / `WebMessageReceived`. The page accepts objects or JSON strings from the host. Messages are ordered; the host should wait for `ready` before sending output. Text is UTF-8 and terminal output may contain ANSI escapes. The prompt is output from the session, not part of this page.

Host to page:

- `{ "type": "data", "data": "..." }` writes terminal output.
- `{ "type": "replay", "data": "..." }` resets the terminal and writes a full recorded replay (attach or keeper reset). Its `cols` and `rows` are the size it was recorded at. When written, the page answers `replayed`. The old picture stands until the new one is whole. With `redrawn: true` it is the finished screen of a new size: the session has that size already, so the page asks for no other one and keeps the reader's place.
- `{ "type": "sizing", "mode": "now" | "screen" | "answer" }` says what happens after the page asked for a size. `now` (the default): the terminal takes it at once. `screen` (a running Claude Code session): the old picture stands until the finished screen (`replay` with `redrawn`) or the size alone (`size`) comes, 1.5 s at most. `answer` (a session of another computer): the size is taken with the next output that begins with a full reset, or after 0.7 s with all that was printed meanwhile.
- `{ "type": "size", "cols": 80, "rows": 24 }` tells the page that the session has this size now, without a new screen.
- `{ "type": "resize" }` asks the page to fit its current container. The host sizes the WebView itself; the page reports the resulting cell dimensions.
- `{ "type": "theme", "theme": "light" | "dark" }` changes the ANSI palette. Optional `background` and `foreground` fields accept six-digit hex colours from the host theme tokens; these override the surface colours without changing ANSI data colours.
- `{ "type": "font", "family": "...", "size": 13 }` changes either or both settings; size is clamped to 9–24 pixels. Omit a field to leave it unchanged.
- `{ "type": "clear" }` clears the viewport and scrollback as supported by xterm's clear operation; it does not send a shell command.
- `{ "type": "find", "query": "...", "direction": "next" | "previous" }` searches; empty query clears search highlights.

Page to host:

- `{ "type": "ready" }` means the bridge listener is installed.
- `{ "type": "input", "data": "..." }` carries keyboard or pasted input to the session.
- `{ "type": "resize", "cols": 80, "rows": 24 }` asks for the size the box has room for: once, 150 ms after the box stopped moving (at once for the first). A resize can arrive before or after `ready`.
- `{ "type": "replayed", "cols": 80, "rows": 24 }` follows a replay (not a `redrawn` one) with the size the box has room for.
- `{ "type": "title", "title": "..." }` reports a terminal title escape.
- `{ "type": "bell" }` reports a terminal bell.
- `{ "type": "link", "uri": "https://..." }` requests opening a detected link. The host decides whether and where to open it; the page never navigates to it.

The page fits rows/cols to `#screen`, the unpadded content box inside the padded `#terminal` card, refits on resize and on display-scale change, and reattaches WebGL after a lost GPU context. Text uses bundled Cascadia Mono (variable, OFL) at weight 500, bold 700.

Selection uses the usual mouse gestures. Ctrl+Shift+C copies selected text; ordinary Ctrl+C remains terminal input. Clipboard permission is controlled by the host.

W12 explicit view actions:

- Host `paste` with `text` uses xterm paste semantics and adds no Return.
- Host `copy` requests the text as it was highlighted, also after the program printed over it or changed the screen, until the person clicks, selects again, types or pastes; host `focus` returns terminal focus.
- Host `copyOnSelect` with `enabled` affects user pointer selection only.
- Page `copy` with `text` is sent after Copy or opted-in pointer selection.
- Page `pasteRequest`, `findRequest`, `findNext` (`previous` boolean), and `contextMenu` ask the owning native view to act.
- Page `findResult` carries the real search `index` and `count`.

Native paste handles files and images only for local sessions. Server sessions show a transfer refusal rather than inserting a PC-only path. Clipboard contents are read only after the user's Paste action.
