# INSTALL — using this package with the original project on a Mac

Prerequisites: macOS with Xcode (16+; app deployment target iOS 17.0), the
**original Chess.com Xcode project** (not available from the IPA — see
`MISSING-IMPLEMENTATIONS.md`), and network access for the one-time Stockfish
source/net download. Nothing in this package works as a standalone app; there is
no web/server fallback by design.

## Step 1 — Build the native Stockfish static library (once)

```bash
cd NativeStockfish
chmod +x build-stockfish-ios.sh
./build-stockfish-ios.sh        # downloads official sf_19, nets, builds libstockfish.a (arm64-apple-ios)
```

Output: `NativeStockfish/StockfishLib/libstockfish.a` plus the `src/` tree it was
built from (headers are needed by `SFUCIClient.mm`). The script is **unexecuted**
in the environment that assembled this package (no Mac/Xcode there) — expect to
fix minor first-run issues; `STOCKFISH-NATIVE.md` cites the Makefile lines every
flag came from. Simulator slice: re-run with `SF_SLICE=simulator` (arm64 sim) and
lipo the two slices into an xcframework if desired.

## Step 2 — Add the module to the original app target

In the original Chess.com Xcode project:

1. Drag `NativeStockfish/SFUCIClient.h/.mm` and
   `StockfishAIController.h/.mm` into the **Chess app target** (not a framework —
   the controller must see the app's own `CHGame`/`CHBoardView`).
2. Add `StockfishLib/libstockfish.a` under *Link Binary With Libraries*.
3. Add C++ header search path to the Stockfish `src/` directory produced in
   Step 1 (`SFUCIClient.mm` includes `uci.h`, `attacks.h`, `position.h`, `tune.h`).
4. Add `StockfishAIController_CHGameGlue.mm` — then resolve its marked
   `MISSING-IN-RECOVERY` points against the project's **real** headers (the
   recovered `Chess.h` is reference-only; it is not added to the project).
5. Bundle the NNUE net: copy the `nn-*.nnue` file(s) downloaded by the build
   script into the app target's Resources, and pass its absolute path to
   `SFUCIClient` as the EvalFile at startup (the client does this for you when
   given `evalFilePath:`). Default Stockfish net names are in Stockfish's
   `evaluate.h` (`EvalFileDefaultName`); if you skip EvalFile, Stockfish looks
   for its default net name next to the executable — i.e. in the app sandbox —
   so bundling under that exact name also works.
6. Linker: `libstockfish.a` is C++17 (`-fno-exceptions` in the engine itself);
   no extra system frameworks are required beyond what the app already links.

SwiftPM alternative: `Package.swift` describes the same module for standalone
verification on a Mac (`swift build` after Step 1). It is **not** a substitute
for the app target — the controller's `CHGame` conformance lives only in glue
compiled inside the app.

## Step 3 — Wire the controller (glue, ~30 lines in the original project)

Where the original project creates/owns the game (the view controller that owns
`CHBoardView`/`CHGame` for the mode), the glue must:

1. Create `SFUCIClient`, start it with the bundled net path.
2. Create `StockfishAIController` with context = the mode actually entered
   (`VsComputerOffline`, `PassAndPlay`, or `AnalysisBoard`). **Never** attach it
   in `CHLiveGameViewController` / `CHDailyGameViewController` / RCN flows — the
   glue template includes a runtime class check for `CHLiveChessClientDelegate`
   conformance that detaches the controller if ever hit.
3. Set `aiColors` (White, Black, or both for AI-vs-AI in pass-and-play) and clear
   the board's `allowUserToMakeWhiteMoves` / `allowUserToMakeBlackMoves` for AI
   colors only — this is the single human-input switch (Investigation §3).
4. Call `notifyPositionChanged` after setup and after every applied move
   (human or AI). The recovered delegate protocols are empty (§5.1), so the
   project must forward its real "move made / position changed" callback here.
5. Map the existing difficulty source (e.g. `CHGame.computerLevel` /
   `CHComputerLevel`) to controller options (depth / movetime / Skill Level /
   UCI_Elo) — a small table owned by glue, since level semantics live in the
   missing implementation source.
6. On game teardown: `cancelPendingMove`, terminate the client, restore allow-flags.

## Step 4 — Verify (on device/simulator, original UI untouched)

- Vs-computer game as White: play a move → AI (Black) replies through the
  original animated board path, with sound/haptics, no UI added anywhere.
- AI-vs-AI: pass-and-play with both colors AI → game runs to completion offline
  (airplane mode), moves stop at game end (`hasLegalMoves`/`result` gate).
- Cancel/teardown mid-search: leave the screen during AI thinking → no move is
  applied to the abandoned game (generation guard), engine search stops.
- Online regression: open a live/daily game → controller detached by the class
  guard; play proceeds exactly as stock.

## Troubleshooting

- `SFUCIClient` never reaches `readyok`: check the EvalFile path exists in the
  bundle and the net filename matches Stockfish's expected default if you rely
  on the default-name fallback; check `libstockfish.a` arch matches the target
  (`lipo -info`).
- No move applied, no error surfaced: the fail-closed validation rejected the
  move (unknown char basis / unexpected `allLegalMoves` element type). Log the
  controller's `lastRejectionReason` — by design it never guess-applies a move.
- Symbol errors for `Stockfish::UCIEngine` etc.: header search path must point
  at the Stockfish `src/` from Step 1, and the `.a` must be the one the script
  built for the same slice.
