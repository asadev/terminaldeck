# SwiftTerm in Terminal Deck

SwiftTerm 1.20.0 (https://github.com/migueldeicaza/SwiftTerm, tag v1.20.0, commit
5d14406844143538cd8f8851d2d8a67c1fe443e5, MIT: `LICENSE`), only the library.
The Mac app and the iPhone app both build this one copy.

Changed here (search for "Terminal Deck:" in the sources):

1. `Terminal.cmdLineFeedBasic`, `Terminal.cmdEraseInLine`: a row that is started or erased by the program is no longer
   marked as the rest of the row above it. Before, rows were glued together when the terminal got wider.
2. `Buffer.resize`: when the screen gets shorter, only blank rows below the cursor are removed; rows with text move up
   into the history. Before, each change of height took text out of the conversation.
3. `SwiftTermBuildInfo.swift` is a fixed file instead of a build plugin's output.
4. `TerminalView.gridSize(for:)`: the columns and rows a view would have at a size, so a new size can wait until it settles.
5. `SelectionService` (`keepText`, `frameDrawn`, `textToCopy`), `feedPrepare`, `linefeed`, `resizeSubviews`,
   `processSizeChange`: output never ends a selection. Before, every piece of output and every new line did, so in a
   program that prints all the time nothing could be copied. Now the selected rows are noted before output changes them
   and compared after each drawn frame (at most 2,000 rows, only changed rows are read). The highlight stays while at
   least half of its rows still show their text, and moves with it, also when a full history throws rows away. When the
   text has been away for a quarter of a second the highlight ends, but Copy still takes what was highlighted, until a
   click, a new selection or typing. A modifier key alone (Command for Copy) and a released key never end it nor scroll, also in
   programs that ask for every key. During a drag nothing ends it. The selection has a lock, because `feed` may run on
   another thread. `Terminal.joinSelectedRows` is the old `_getSelectedLines`, which now also joins the noted rows.
   Tests: `swift test --package-path vendor/SwiftTerm --filter SelectionOutputTests`.
