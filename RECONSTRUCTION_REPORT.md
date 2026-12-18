# CHESS44 reconstruction report — Phases 1–6, evidence-backed

**Verdict up front:** a genuinely buildable, original Chess.com 4.10.44 iOS
application **cannot legitimately be reconstructed from the IPA material** —
not for lack of effort in this environment, but because the material an IPA
contains (compiled Mach-O + compiled resources) does not include the items a
build consumes (implementation source + Xcode project + asset sources +
signing). No fake Xcode project and no placeholder implementations were created
to disguise that. What *was* produced — verified this session — is the complete
native Stockfish integration code against the real recovered architecture, a
reproducible ARM64-iOS Stockfish build script, and this exact accounting of
what blocks compilation. Phase 5's Mac/Xcode verification could not be run:
this environment is a browser sandbox with no working native compiler at all
(evidence in `BUILD-ENVIRONMENT-AUDIT.md`).

Input verification (recomputed this session, pure-JS SHA-256 sanity-checked
against the `abc` test vector):

- `chess44-recovered-source.zip` — 61,253,403 B —
  `db262d8420680bbd8a320632503df6d4d23aed9c56964367cfc73e0a67dc38f8` ✅ unchanged
- `chess44-native-stockfish.zip` — 45,069 B —
  `770e5ae8f7e5c51dd22b3a66890d1751831af5b23256efe9616b658db5f641f1` ✅ unchanged
- Original IPA untouched throughout (216,080,078 B, 6,521 entries).

## Phase 1 — Investigation (complete; details in NATIVE_INVESTIGATION.md)

- **Native headers/interfaces:** 43 reconstructed headers (one per Mach-O) in the
  recovery; main target `Chess.h` declares 7,808 classes, 1,976 protocols,
  73,471 methods across 40 binaries (`macho_inventory.json` totals, verified).
  Main binary `Chess` is 147,752,928 B, `minos` = iOS 17.0.0, SDK 26.5.0.
- **Compiled frameworks:** 35 bundles ship as binaries only — React/ReactNative*
  (8), FB SDKs, Intercom, InMobi, Vungle, DTB, Confiant, Lottie, Rive, RxSwift,
  hermesvm, design-system bundles (Fonts/Icons/MotionAssets/Sounds), localization,
  Watch/Widget companions. No sources, no manifests.
- **Resources:** 829 compiled `.nib`, 640 `.storyboardc`, 22 compiled `.car`,
  180 binary plists (→XML in recovery), 3,734 `.strings`, sounds/fonts/Rive/JSON.
  **Zero** `.storyboard/.xib/.xcassets` sources, zero `.swift/.m/.mm`, zero
  `.xcodeproj` (counts recomputed from the IPA central directory).
- **Engine integration points:** `CHGame.makeEngineMove` (`Chess.h:5583`),
  `CHBoardView.makeEngineMove` (`:4480`),
  `CHEngineInteractionManager` (`:4981`, `thinkMoveWithInitialFEN:…:5035`),
  `Chess.EngineStarter` (`:38602`), `EngineController.*` Swift module (ivars only,
  statically linked in the main Mach-O). Embedded Stockfish-family engine strings
  present (`STOCKFISH_18_NNUE`, `CEE_UCI`); engine compiled in, not separable.
- **Build-configuration requirements derivable:** bundle `com.chess.iphone`,
  deployment target iOS 17.0, SDK 26.5-era toolchain, ARM64 device (+simulator
  slices for frameworks at build time in the original project), C++17 for engine
  modules, React Native/Hermes runtime presence. Per-target settings themselves
  are in the missing project (MISSING-IMPLEMENTATIONS.md §B).

## Phase 2 — Project reconstruction decision

Options considered, with the reason each was accepted or rejected:

1. **Rewrite the app from reconstructed headers.** Rejected — forbidden and
   futile: faithful bodies for 73,471 methods across the app + 8 React Native
   modules cannot be derived from signatures; anything written would be invented
   implementation wearing original class names, i.e. a fake. Also violates
   "retain the original architecture" (a reimplementation is not the original).
2. **Wrap the precompiled `Chess` Mach-O in a fabricated `.xcodeproj`.**
   Rejected — that is repackaging/sideloading, not building. There are no app
   object files to link (the Mach-O *is* the linked product), compiled
   `.nib/.storyboardc/.car` artifacts are build *outputs* whose source inputs
   don't exist, and execution still needs a valid signature + entitlements +
   provisioning that are not recoverable (MISSING §D). A project file that
   merely embeds a 147 MB prebuilt binary would be exactly the placeholder
   completion the task forbids.
3. **New clean-room app reusing recovered art/assets.** Rejected — replaces the
   original interface/architecture (violates Phase 4) and still requires
   inventing the entire app (menus, navigation, account flows).
4. **Integrate into the original project.** This is the only legitimate path —
   and it is precisely what the delivered code + `INSTALL.md` implement. It
   requires the original Xcode project/source, which the IPA does not contain.

**Phase 2 conclusion:** reconstruction of a buildable *original* application
from the IPA alone is impossible. This is a property of the artifact (an IPA
ships build outputs, not build inputs), documented item-by-item in
`MISSING-IMPLEMENTATIONS.md` §A–§E.

## Phase 3 — Stockfish integration (code complete; native compile pending a Mac)

Delivered and (this session) further verified against the real Stockfish 19
headers fetched from the official `sf_19` archive:

- `SFUCIClient` (ObjC++): in-process `UCIEngine::loop()` thread over pipes
  replicating sf_19 `main()` (`src/main.cpp:39-52`). Signatures verified:
  `CommandLine(int,char**)` `misc.h:515-517`, `Attacks::init()` `attacks.h:42`,
  `Position::init()` `position.h:88`, `Tune::init(OptionsMap&)` `tune.h:159`.
  Loop semantics relied on: stdin-driven when argc==1 (`uci.cpp:104`), `stop`
  ≠ `quit` (`:113-114`), exit only on `quit` (`:188`). Default net name
  `nn-1a298aa575a0.nnue` (`evaluate.h:36`), fetched by `make net`
  (`Makefile:1231-1232` → `scripts/net.sh`).
- `StockfishAIController`: FEN sync from `CHGame`, UCI→model validation
  (legal-set membership + runtime char-basis self-check against the model's own
  `isValidMove…`), animated application through the existing model path,
  offline-context guard, AI-vs-AI chaining, generation-guarded cancellation,
  stale-position re-check before applying, exactly-once completions.
- `build-stockfish-ios.sh`: compiles the Makefile's own `SRCS` (`:79-84`, minus
  `main.cpp`) with the apple-silicon flag set (`-DUSE_POPCNT` `:773-774`,
  `-DUSE_NEON=8` `:858`, `-march=armv8.2-a+dotprod -DUSE_NEON_DOTPROD` `:868-869`,
  `-O3` `:728-730`) for `arm64-apple-ios17.0`; archives `libstockfish.a`.
  Five defects found in self-review were fixed before packaging (see
  TESTING-REPORT.md). **Not compiled** — see Phase 5.

## Phase 4 — Gameplay preservation (by construction, pending compile)

The design touches no UI: human input is replaced only by clearing
`CHBoardView.allowUserToMakeWhiteMoves/BlackMoves` for AI colors and applying
moves through `CHGame`'s existing animated path — original board, animations,
sounds, menus and navigation are the original code's own, if compiled. Account
functionality likewise exists only inside the missing original project; nothing
in this package implements or alters accounts, and no network code exists in
the integration. Online/ranked automation: hard-excluded (context enum +
`CHLiveChessClientDelegate` runtime guard in glue).

## Phase 5 — Real build verification: NOT RUN (no Mac exists here)

Every item — ARM64 compilation, engine linking, resource bundling, launch,
offline play, AI-vs-AI, promotion/castling, engine restart, memory/stability —
requires macOS + Xcode + iOS SDK/simulator. This environment has none of these
and its browser Clang toolchain cannot execute at all (verbatim evidence in
`BUILD-ENVIRONMENT-AUDIT.md`). **There are therefore no build logs**, because
no build ran; fabricating any would violate the task's evidence rule. The
exact Mac-side checklist is in `TESTING-REPORT.md` §3.

## Phase 6 — Deliverables in this package

1. Native integration source (SFUCIClient, StockfishAIController, CHGame glue
   template, Swift facade) — complete logic, uncompiled here (stated, not hidden).
2. Stockfish 19 (sf_19) build script + verified integration facts
   (`STOCKFISH-NATIVE.md`); engine binary itself is produced by running the
   script on a Mac (GPLv3 — see licensing note there).
3. Resources: none added (originals remain in the recovered ZIP/IPA);
   the one required add is the Stockfish NNUE net, fetched by the script.
4. Build configuration: `Package.swift` (module verification) + `INSTALL.md`
   (app-target integration); the original `.xcodeproj` is missing (§Phase 2).
5. Installation instructions: `INSTALL.md`.
6. Build logs: none exist — see Phase 5. Environment audit attached instead.
7. Testing report: `TESTING-REPORT.md` (what was actually verified vs not run).
8. Missing-component report: `MISSING-IMPLEMENTATIONS.md` + Phase 2 above.

**To finish on a Mac:** obtain the original project (or a licensed source copy),
run `build-stockfish-ios.sh`, add the three `.mm` files + glue to the app target,
resolve the two marked `MISSING-IN-RECOVERY` glue points (CHGame `result` enum
mapping, promotion-char convention) against the real headers, then execute the
Phase-5 checklist in TESTING-REPORT.md §3. Until then, any claim of a buildable
Chess.com+Stockfish app from this IPA would be false, and this package does not
make it.
