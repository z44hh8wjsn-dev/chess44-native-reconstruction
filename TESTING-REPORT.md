# Testing report — what was verified, and what was not

## 1. Actually performed (evidence-backed)

### 1.1 Input integrity (this session)
- `chess44-recovered-source.zip`: SHA-256 recomputed =
  `db262d8420680bbd8a320632503df6d4d23aed9c56964367cfc73e0a67dc38f8` (61,253,403 B) — matches manifest. ✅
- `chess44-native-stockfish.zip`: SHA-256 recomputed =
  `770e5ae8f7e5c51dd22b3a66890d1751831af5b23256efe9616b658db5f641f1` (45,069 B) — matches prior delivery. ✅
- Hash implementation sanity-checked against the known `sha256("abc")` vector before use. ✅
- IPA inventory recomputed from its central directory (6,521 entries):
  `.swift`=0, `.m`=0, `.storyboard`=0, `.xib`=0, `.xcassets`=0, `.xcodeproj`=0;
  `.nib`=829, `.storyboardc`=640, `.car`=22, `.plist`=180, frameworks=35. ✅
- Mach-O inventory totals re-read: 40 binaries, 7,808 classes, 1,976 protocols,
  73,471 methods; main binary minos iOS 17.0.0 / SDK 26.5.0. ✅

### 1.2 Recovered-header citations (spot-verified by search this session)
- `CHEngineInteractionManager` methods incl. `thinkMoveWithInitialFEN:…` (:5035),
  `receivedBestMove:ponderMove:` (:5039), `bestMove:` (:5048), `+sharedInstance` (:5083). ✅
- `makeEngineMove` on both `CHGame` (:5583) and `CHBoardView` (:4480). ✅
- Empty protocols `CHEngineInteractionManagerDelegate` (:93203), `CHGameDelegate`
  (:93231), `CHBoardViewDelegate` (:93249); `CHBoardViewDataSource` 4 methods (:93252). ✅
- `CHMoveSourceDestination` char fields + `initSR:SF:DR:DF:PP:` (:10456-10476). ✅
- `CHLiveChessClientDelegate` conformers incl. live (:6159), daily (:2890), RCN (:1338). ✅
- `Chess.EngineStarter` (`:38602-38610`), `EngineController.*` ivar-only classes (`:50646+`). ✅

### 1.3 Stockfish sf_19 facts (fetched official source, verified this session)
- Entry: `main.cpp:39-52` (Attacks/Position init, UCIEngine, Tune::init, loop). ✅
- `CommandLine(int, char**)` `misc.h:515-517`; `Attacks::init()` `attacks.h:42`;
  `Position::init()` `position.h:88`; `Tune::init(OptionsMap&)` `tune.h:159`. ✅
- Loop: stdin when argc==1 `uci.cpp:104`; `stop`≠`quit` `:113-114`; exit on
  `quit` `:188`; `uci`/`isready`/`ucinewgame` handling `:123-145`. ✅
- Default net `nn-1a298aa575a0.nnue` `evaluate.h:36`; `make net` → `scripts/net.sh`
  `Makefile:1231-1232`. ✅
- `SRCS` list `Makefile:79-84`; apple-silicon flags `:773-774/:858/:868-869/:728-730`;
  Darwin macOS-flag injection `:598-606` (why the script compiles directly). ✅
- Release pin: sf_19 is the latest official release (GitHub API, 2026-09-05). ✅

### 1.4 Code review of the native client (defects found and fixed pre-package)
1. Stray token in `SFUCIClient.h` start declaration — removed.
2. `terminate` set `_terminated` before sending `stop`/`quit`, and
   `sendCommand:` refused to send while terminated — `quit` could never be
   delivered. Guard fixed (fd/engine-died checks only).
3. Pipe-end close race: parent closed engine-side fds that the engine thread
   might not have `dup2`ed yet (EBADF risk). Parent copies now closed after join.
4. `stopSearch` read `_searchGeneration` outside the lock — moved inside.
5. Engine-side fd ivars defaulted to 0 (= stdin) instead of -1 — initialized.

### 1.5 Prior prototype semantics (context only, NOT native evidence)
The superseded web prototype's adapter passed 43/43 behavioral tests against
real Stockfish 19 WASM (start/stop/drain/timeout/castling/en-passant/restart).
`SFUCIClient` mirrors those semantics in native form (idempotent start, stop
without quit, stale-bestmove drain, exactly-once completion, busy rejection).
This is design precedent, not a native test result.

## 2. NOT performed — zeros, explicitly

| Phase-5 item | Status |
|---|---|
| Native ARM64 compilation (app or engine) | ❌ NOT RUN — no Mac/Xcode/SDK; browser Clang cannot execute here (BUILD-ENVIRONMENT-AUDIT.md) |
| Engine linking (`libstockfish.a` into app) | ❌ NOT RUN |
| Resource bundling (NNUE net into app) | ❌ NOT RUN (script fetches net; bundling happens in Xcode project) |
| Application launch (simulator/device) | ❌ NOT RUN |
| Offline chess gameplay (AI moves through original board) | ❌ NOT RUN |
| AI-vs-AI native game | ❌ NOT RUN |
| Promotion & castling through native path | ❌ NOT RUN (controller logic handles both UCI shapes; unexecuted) |
| Engine restart (terminate→start) native | ❌ NOT RUN |
| Memory/stability (Leaks, footprint, soak) | ❌ NOT RUN |

No build logs exist because no build ran. Nothing above is claimed done.

## 3. Mac verification checklist (run verbatim on a real Mac + Xcode 26.x)

1. `./NativeStockfish/build-stockfish-ios.sh` — expect `libstockfish.a`
   (arm64-apple-ios17.0) + `nn-*.nnue` in `StockfishLib/`; keep full log.
   Fix first-run issues if any; record them.
2. `swift build` (repo-root `Package.swift`) — module-only compile check for
   SFUCIClient/StockfishAIController (no CHGame dependency in these two files).
3. Add the `.mm` files + glue to the **original** app target; resolve the two
   `MISSING-IN-RECOVERY` glue points against real headers (`CHGame result`
   enum mapping; promotion-char convention) — log both resolutions.
4. Build the app for simulator (arm64 sim slice: `SF_SLICE=simulator` engine
   rebuild + lipo/xcframework) and for device; keep `xcodebuild` logs.
5. Launch; vs-computer game as White and as Black (play Black → AI is White):
   verify animated replies, sounds, no added UI; test promotion and castling
   positions (set up via analysis board FEN load if available).
6. Pass-and-play AI-vs-AI both colors, airplane mode, run to a result;
   verify termination (mate/stalemate/draw gates stop the loop).
7. Engine lifecycle: start→search→cancel mid-search (leave screen)→re-enter;
   terminate→restart; repeat 20×; watch for stale moves after cancel.
8. Instruments: Leaks + Allocations during 10 AI-vs-AI games; `footprint`
   should be flat after warm-up (Hash 16 MiB default).
9. Online regression: live + daily games — confirm controller detached
   (glue class guard) and stock behavior unchanged.
10. Archive every log verbatim with the delivery; report failures as found.

## 4. Known residual risks for the Mac run

- `CommandLine` usage is verified, but `SFUCIClient`'s fd-redirection of the
  whole process (fds 0/1) must be validated on device (any library using
  `printf` while the engine runs would write into the pipe — app code
  generally uses `os_log`; verify no first-party `std::cout` paths exist).
- `std::cin` buffering over a pipe under `getline` on Darwin: standard
  pattern, but confirm first `uci`→`uciok` round-trip latency on device.
- Glue unknowns (`result` enum, promotion char, `allLegalMoves` element type,
  char basis) are runtime-probed/fail-closed by design; the Mac run should
  log which basis/element-type reality was found and bake it into glue.
- Stockfish 19 `make net` script (`scripts/net.sh`) network fetch must succeed
  at build time; mirror the net file if the build machine is offline.
