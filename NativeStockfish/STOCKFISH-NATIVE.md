# Stockfish native (iOS) — verified facts from the official sf_19 sources

Version pin: **Stockfish 19, tag `sf_19`** (latest official release,
published 2026-09-05; verified via the GitHub releases API during assembly).
Source archive: `https://github.com/official-stockfish/Stockfish/archive/refs/tags/sf_19.zip`
(373,314 bytes — sources only; NNUE nets are **not** in the git archive).

All line references below are to the fetched sf_19 tree
(`src/Makefile`, `src/main.cpp`, `src/uci.h`, `src/uci.cpp`).

## Entry point used by SFUCIClient

`src/main.cpp:39-52` — stock `main()`:

```cpp
Attacks::init();
Position::init();
auto cli = CommandLine(argc, argv);
auto uci = std::make_unique<UCIEngine>(std::move(cli));
Tune::init(uci->engine_options());
uci->loop();
```

`SFUCIClient.mm` replicates exactly this (minus `main` itself) on a dedicated
thread with fd 0/fd 1 redirected to pipes. `UCIEngine` is declared in
`src/uci.h:40-44` (`void loop();`).

### UCI loop semantics SFUCIClient relies on (src/uci.cpp)

- Reads commands with `getline(std::cin, cmd)` when `argc == 1` (:104);
  EOF is treated as `quit` (:104-105).
- Loop exits only on `quit` (:188: `while (token != "quit" && cli.argc <= 1)`).
- `stop` (and `quit`) call `engine.stop()` (:113-114) — **`stop` halts the
  search without exiting**, which is why `stopSearch` can send `stop` safely
  and only `terminate` sends `quit`.
- `uci` → prints options + `uciok` (:123-129); `isready` → `readyok` (:144-145);
  `ucinewgame` clears search state (:142-143); bestmove is printed by
  `on_bestmove` (:693-694, `bestmove … ponder …`).

### API signatures — verified against fetched sf_19 headers (2026-12-18)

- `CommandLine(int _argc, char** _argv)` — `src/misc.h:515-517`
  (move ctor defaulted, :521). `SFUCIClient` constructs
  `CommandLine(1, argv)` with `argv = {"stockfish", nullptr}` so the loop
  takes the interactive stdin path. **Matches main.cpp's usage.**
- `Attacks::init()` — `src/attacks.h:42` (`namespace Attacks { void init(); }`)
- `Position::init()` — `src/position.h:88`
- `Tune::init(OptionsMap&)` — `src/tune.h:159`; `UCIEngine::engine_options()`
  returns that map (`src/uci.h:56`), exactly as `main.cpp:48` calls it.
- Default net: `#define EvalFileDefaultName "nn-1a298aa575a0.nnue"` —
  `src/evaluate.h:36`. `make net` (`src/Makefile:1231-1232`) runs
  `../scripts/net.sh`, which downloads the nets named there. Bundle
  `nn-1a298aa575a0.nnue` (plus any sibling `nn-*.nnue` the script fetches)
  and pass its path via `EvalFile`, or bundle it under this exact default
  name next to the executable.

## Makefile findings (why the build script compiles sources directly)

- `SRCS` list: `src/Makefile:79-84` (24 files incl. `main.cpp`, syzygy and nnue
  subtrees). The build script uses this exact list minus `main.cpp`.
- Supported `ARCH` values (:158-167) contain **no iOS target**. Closest is
  `apple-silicon` (:397-404: `arch = arm64`, prefetch/popcnt/neon/dotprod,
  `arm_version = 8`) — that is macOS ARM64.
- Darwin branch (:598-606) appends `-mmacosx-version-min=10.15 -arch $(arch)`.
  For an iOS compile those macOS flags must not be present, so driving the
  Makefile with cross flags would fight its own flag assembly. Direct
  `clang++` compilation (build script) avoids inventing Makefile overrides.
- Flag set reused from the Makefile's apple-silicon configuration:
  - `-DUSE_POPCNT` — Makefile:773-774 (arch in `armv8 arm64 …` list)
  - `-DUSE_NEON=8` — Makefile:858 (`-DUSE_NEON=$(arm_version)`)
  - `-march=armv8.2-a+dotprod -DUSE_NEON_DOTPROD` — Makefile:868-869
  - `-O3 -funroll-loops` — Makefile:728-730 (`optimize = yes`)
  - `-DNDEBUG` — Makefile:715 (`debug = no`)
  - `-fno-exceptions -std=c++17` — Makefile:501 (base CXXFLAGS)
- Nets: `make net` downloads the default NNUE nets (help text :1019; net name
  read from `evaluate.h` `EvalFileDefaultName` :1120; section :1230). The
  build script runs it and lists the resulting `nn-*.nnue` files to bundle.
  Embedding nets into the binary (the Makefile's universal-build
  `nnue_embed.o` path, :86/:1491) is a macOS/universal-binary concern and is
  intentionally not used for iOS; the client passes `EvalFile` explicitly.

## iOS embedding constraints addressed

- **No subprocesses:** iOS apps cannot `NSTask`-spawn a helper engine binary
  (and the App Store forbids embedded executables). Stockfish therefore runs
  in-process: its UCI loop on a dedicated thread, stdio redirected to pipes.
  Save/restore of fds 0/1 brackets the loop; application code must use
  `os_log`, not `printf`/`std::cout`, while the engine is started
  (documented in SFUCIClient.mm).
- **Lifecycle:** start is idempotent with handshake timeouts; `stop` never
  quits; `quit` only in `terminate`; threads joined; restartable. This mirrors
  the semantics independently verified for the earlier adapter prototype
  (stop-then-reuse, stale-bestmove drain, exactly-once completion).
- **Memory:** engine Hash defaults to 16 MiB (mobile-sane), Threads defaults
  to 1 (settable), NNUE net is memory-mapped/read by Stockfish from the
  bundle path. No engine state survives `terminate` (thread joined, UCIEngine
  destroyed with the loop function's scope).
- **Offline:** the engine reads only its bundled `.nnue` file. No network,
  no tablebase path (syzygy code is compiled in but unused without files;
  `SyzygyPath` is never set by the client), no telemetry.

## Licensing

Stockfish is GPLv3 (see `src/main.cpp` header; full text `COPYING` in the
source archive — not bundled in this package, fetch with the source).
Distributing an app that links `libstockfish.a` triggers GPL obligations
(corresponding source availability). This package is for building/inspection;
check your distribution terms before shipping. Chess.com's own embedded
engine in the original binary is under its own terms and was not extracted
or reused here.

## Compile status

Neither `build-stockfish-ios.sh` nor the ObjC++ client was executed/compiled
in the assembling environment (browser sandbox; no Xcode, no iOS SDK, and
the browser Clang toolchain cannot execute there — see
BUILD-ENVIRONMENT-AUDIT.md). Every externally verifiable fact above (entry
points, loop semantics, Makefile flags/lines, release pin, and — since
2026-12-18 — the `CommandLine`/`init` signatures and the default net name
`nn-1a298aa575a0.nnue`) was checked against the actual fetched sf_19 sources.
