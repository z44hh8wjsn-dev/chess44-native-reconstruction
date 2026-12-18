# Chess.com iOS 4.10.44 — native Stockfish integration package

**Native iOS only.** This package contains no web application, no localhost server,
no browser UI, and no JavaScript chess frontend. Those were an earlier, superseded
prototype; they are deliberately excluded here.

## What this package is

**Reconstruction update (this revision):** `RECONSTRUCTION_REPORT.md` records the
Phase 1–6 decision analysis — including why an original-app Xcode project cannot
legitimately be reconstructed from the IPA (with the rejected alternatives and
reasons) — `BUILD-ENVIRONMENT-AUDIT.md` documents why no Mac/Xcode build could
run in the assembling environment (with the attempted-toolchain evidence), and
`TESTING-REPORT.md` separates what was actually verified from the explicit
not-run list plus the exact Mac checklist. The Stockfish API signatures the
client depends on (`CommandLine`, `init` functions, default net name
`nn-1a298aa575a0.nnue`) were verified against the fetched sf_19 headers in
this revision.

A native-integration deliverable built from the recovered Chess.com 4.10.44 IPA
(`com.chess.iphone`, 6,521 entries):

- `NATIVE_INVESTIGATION.md` — the recovered native class map: actual game controller
  chain, human-input → validation → move-application pathway, existing native engine
  seam (`CHEngineInteractionManager`, `Chess.EngineStarter`, `EngineController`
  module), offline-vs-online mode classification, and an interface-sufficiency matrix.
  Every claim cites a recovered header file and line number.
- `MISSING-IMPLEMENTATIONS.md` — exactly what is missing to produce a compilable
  original Chess.com application from the IPA recovery, with inventory evidence.
- `NativeStockfish/` — newly written native code:
  - `SFUCIClient.h/.mm` — in-process Stockfish UCI client (ObjC++): dedicated engine
    thread running Stockfish's own `UCIEngine::loop()` over pipes, UCI handshake,
    options, search with timeout/stop/drain semantics, and explicit lifecycle.
  - `StockfishAIController.h/.mm` — AI player controller written against the
    recovered `CHGame`/`CHBoardView` selectors: FEN sync out of the model, UCI move
    validation against the model's legal-move APIs, application through the model's
    existing animated move path, offline-context guard, AI-vs-AI support.
  - `StockfishAIController_CHGameGlue.mm` — template glue that binds the controller
    to the real `CHGame` inside the original app target (see its header comments).
  - `StockfishAIControllerSwift.swift` — Swift facade for Swift call sites.
  - `build-stockfish-ios.sh` — builds Stockfish 19 (`sf_19`) as a static library for
    `arm64-apple-ios` with the exact flags taken from Stockfish's own Makefile.
  - `Package.swift` — SwiftPM manifest for the `NativeStockfish` module only.
  - `STOCKFISH-NATIVE.md` — Stockfish entry points, Makefile findings, iOS caveats.
- `INSTALL.md` — how to use this package with a Mac + Xcode and the original project.
- `backup-manifest.json` — preserved backup files and SHA-256 hashes (verified).

## What this package is not — read this before expecting an `.app`

**The recovered IPA does not contain the original application source.** An IPA ships
compiled Mach-O binaries, not `.swift`/`.m` files or an Xcode project. The inventory
proves it: 0 Swift sources, 0 Objective-C sources, 0 `.storyboard`/`.xib` sources,
0 `.xcassets`, 0 `.xcodeproj` — versus 829 compiled `.nib`, 640 `.storyboardc`,
22 compiled `Assets.car`, and 35 framework binaries. The 43 `.h` files in the
recovery are *reconstructed interfaces* parsed from Mach-O metadata; no method
bodies exist anywhere in the material.

Therefore a complete, compilable Chess.com (or a Chess.com fork with Stockfish
linked in) **cannot be produced from this material alone**, and this package does
not pretend otherwise. Inventing the missing `CHGame`/`CHBoardView` implementations
would violate the task's explicit instruction. `MISSING-IMPLEMENTATIONS.md` lists
every missing item precisely.

What *can* be delivered — and is delivered here — is:
1. a proven map of where the AI controller attaches in the original architecture,
2. real, complete native adapter/controller code written against the recovered
   interfaces (with every unknown flagged at the exact call site), and
3. a reproducible ARM64 iOS Stockfish build.

A developer who holds the original Xcode project (or a licensed source copy) can
compile this code into that project per `INSTALL.md`. Nobody can compile it into a
Chess.com app from the IPA alone, because the app's own implementation files do not
exist in the IPA.

## Compile status (honest)

- The native code in `NativeStockfish/` has **not been compiled** in the environment
  where this package was assembled: there is no Mac, Xcode, iOS SDK, or clang
  cross-toolchain there. It is complete logic, not a syntax-checked build.
- `build-stockfish-ios.sh` has likewise **not been executed**. Its flags and source
  list are copied from the official Stockfish 19 Makefile (cited line-by-line in
  `STOCKFISH-NATIVE.md`), but the first run on a Mac may still surface fixes.
- Nothing in this package should be described as a finished, compiled integration.
  The integration *design* is finished and evidence-based; the *build* requires the
  missing original project (see above) plus a Mac.

## Backups (untouched)

The original recovery ZIP is preserved byte-for-byte and was not modified:

- `chess44-recovered-source.zip` — 61,253,403 bytes —
  SHA-256 `db262d8420680bbd8a320632503df6d4d23aed9c56964367cfc73e0a67dc38f8`
- Earlier web-prototype ZIPs are also preserved as backups (superseded, not part of
  this deliverable): v1 SHA-256 `e597089f…483c6352…cb29`, v2 `a6d2ab8d…294`.

See `backup-manifest.json` for the full manifest and verification method.

## Safety boundary (unchanged)

The AI controller refuses to act outside supported offline/practice contexts. It
contains a hard guard against the online live/daily flows (the
`CHLiveChessClientDelegate` controllers). Automating moves in online/ranked play
would be covert assistance against real opponents and is not implemented anywhere
in this package.

## Standalone host app + IPA build (new)

This repository also contains a legitimate, clean-room **host application**
(`App/`, generated `.xcodeproj` from the committed XcodeGen spec `project.yml`)
built around the unchanged `NativeStockfish` integration above. It lets you
produce an installable `.ipa` on GitHub Actions (macOS runner + Xcode 26):

- **App:** `Chess44Host`, bundle ID `dev.chess44.hostapp`, iOS 17.0 minimum,
  ARM64 device build. Original Swift chess model (`App/Sources/ChessModel.swift`,
  full legal move generation + FEN) implementing `SFGameModel`; SwiftUI board
  drawn entirely in code. **No Chess.com source code or assets are used** —
  this is a standalone host app, not the Chess.com application (whose Xcode
  project remains unavailable; see `MISSING-IMPLEMENTATIONS.md`).
- **Engine:** official Stockfish `sf_19` built by
  `NativeStockfish/build-stockfish-ios.sh`, statically linked; the default
  NNUE net (`nn-1a298aa575a0.nnue`, fetched by Stockfish's own `make net`)
  is staged into `App/Resources/` by CI and passed to `SFUCIClient` as the
  `EvalFile` path (the same net is also embedded in `libstockfish.a` via
  Stockfish's INCBIN, so the engine runs even without the external file).
- **Modes:** Human vs AI (offline), Pass & Play, AI vs AI (offline),
  Analysis (FEN load). Online/ranked play does not exist in this app, and
  `StockfishAIController`'s hard offline-only guard is preserved as-is.
- **CI:** `.github/workflows/build.yml` builds device + simulator Stockfish,
  runs `Tests/` (rules perft counts + real-engine UCI/controller/stale-drop
  tests) in an iOS Simulator, archives the Release app for physical devices,
  exports an **unsigned** IPA (sign with a personal certificate — e.g.
  AltStore/Sideloadly — before installing), verifies its structure, and
  uploads it as the `Chess44Host-IPA` Actions artifact with logs/reports.
  An IPA must only be claimed/downloaded from a run whose export step
  actually succeeded; see `BUILD-RESULT.md` for the recorded run.
