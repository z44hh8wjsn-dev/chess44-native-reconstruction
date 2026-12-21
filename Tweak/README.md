# Chess44 AI tweak — injected dylib mod menu (offline only)

`CH44Tweak.mm` is an original, clean-room injected dynamic library for a
**personally decrypted** copy of the Chess.com 4.10.44 app. It contains no
Chess.com code or assets. When loaded into the app process it:

- adds a small floating **AI** button (own `UIWindow`, touches fall through
  to the game everywhere else),
- opens a panel to enable/disable the AI, choose its color(s), and strength,
- bridges the app's own `CHGame`/`CHBoardView` objects (dynamic selector
  calls using only metadata-recovered selectors — see
  `../NATIVE_INVESTIGATION.md`) to the delivered `StockfishAIController`,
- polls the model FEN and notifies the controller after every position
  change, clears the board's allow-user flags for AI colors, and lets the
  app's own board animate/sound every engine move.

## Hard offline-only guard (by design)

Context is detected before any engine search is created by combining the board's responder chain with the actual owning view-controller hierarchy. The owner lookup walks the board view's ancestor chain and the containing window's child/presented/navigation/tab controllers; it is bounded and exception-safe:

- Any controller conforming to `CHLiveChessClientDelegate`, or any
  `CHLiveGameViewController` / `CHDailyGameViewController` /
  `CHLegacyRCNGameViewController` in either chain → **online: refused**.
- `CHAnalysisBoardViewController` → Analysis; `CHPassPlayGameViewController`
  → Pass & Play; a recognized offline game controller → vs. Computer.
- Anything else → **unknown: refused** (fail-closed). The panel reports the
  discovered owning-controller class chain to make misses diagnosable.

On top of that, `StockfishAIController` re-checks the context before every
search and refuses `OnlineLiveOrDaily`/`Unknown`. This build deliberately does
not enable engine assistance in Chess.com live/daily games, including private
challenges; use a separate private chess app/build for engine-assisted matches.

## Engine

Statically links the same Stockfish 19 `libstockfish.a` as the host app. The
tweak starts the engine with a `nil` EvalFile path, so Stockfish uses the
default NNUE net **embedded** in the library (INCBIN, Stockfish
`src/nnue/network.cpp`) — no net file needs to be added to the app bundle.
(The host-app test suite verifies the nil-path embedded-net mode.)

## Build

CI: `.github/workflows/build-tweak.yml` builds Stockfish for
`arm64-apple-ios17.0` and compiles the dylib, uploading it as the
`Chess44Tweak-dylib` artifact (unsigned; your signing tool signs it at
install time).

Manual build on a Mac (after running `NativeStockfish/build-stockfish-ios.sh`):

```sh
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
clang++ -target arm64-apple-ios17.0 -isysroot "$SDK" -O2 -std=c++17 -fobjc-arc \
  -INativeStockfish/include -INativeStockfish/StockfishLib/Stockfish-sf_19/src \
  -DUSE_POPCNT -DUSE_NEON=8 -DUSE_NEON_DOTPROD -march=armv8.2-a+dotprod \
  -dynamiclib -install_name @rpath/Chess44Tweak.dylib \
  -o Chess44Tweak.dylib \
  NativeStockfish/SFUCIClient.mm NativeStockfish/StockfishAIController.mm \
  Tweak/CH44Tweak.mm \
  -framework Foundation -framework UIKit \
  -LNativeStockfish/StockfishLib -lstockfish -lc++
```

## Install into your own decrypted copy (personal use)

1. Obtain **your own decrypted** copy of the 4.10.44 IPA (the App Store
   binary is FairPlay-encrypted; decryption is done on your own device).
2. Run `./Tweak/inject.sh <decrypted.ipa> <Chess44Tweak.dylib> Chess44-Mod.ipa`
   (needs `optool`; see the script header).
3. Sign and install `Chess44-Mod.ipa` with your personal certificate
   (AltStore / Sideloadly / TrollStore).
4. In the app, open a supported **offline** game (vs. Computer / Pass & Play /
   Analysis), tap **AI**, enable it, choose color/strength, close the panel
   and play your move — the engine replies through the normal animated path.

Do not redistribute the decrypted IPA, the modified IPA, or Chess.com
assets. The dylib breaks on app updates until re-injected. Runtime behavior
inside the real Chess.com app is **not** CI-verified (no device with the app
is available in CI); what CI verifies is that the tweak + engine compile and
link for arm64 iOS and that the underlying engine/controller logic passes
the simulator test suite. First-run selector/basis mismatches fail closed
(move dropped, reason shown in the menu status line) rather than corrupting
the game.
