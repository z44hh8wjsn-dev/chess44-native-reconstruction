# Build result — VERIFIED SUCCESS on GitHub Actions macOS runner

- Run: https://github.com/z44hh8wjsn-dev/chess44-native-reconstruction/actions/runs/50298178857
- Conclusion: **success** (workflow_dispatch, head `9957a16`, 2026-12-18 12:46–12:58 UTC)
- Runner: macOS (Apple silicon), Xcode 26.6, iPhoneOS 26.5 SDK, clang targeting `arm64-apple-ios17.0`

Steps (all success):
1. `Build Stockfish 19 for iOS (arm64-apple-ios17.0)` — official sf_19 sources compiled
   with the Makefile's apple-silicon flags; `libstockfish.a` archived (25 objects,
   95 MB, `arm64` per `lipo -info`), NNUE nets fetched via Stockfish's `make net`.
2. `Verify engine library` — `nm -C` shows `T Stockfish::UCIEngine::loop()`.
3. `Build NativeStockfish module for iOS` — `xcodebuild build -scheme NativeStockfish
   -destination 'generic/platform=iOS'` **BUILD SUCCEEDED**:
   `SFUCIClient.mm` and `StockfishAIController.mm` compiled (ObjC++, ARC),
   Swift facade compiled, linked against `libstockfish.a`.

## Defects found by the real compiler and fixed during bring-up

1. `Package.swift`: invalid `headers:` argument → headers moved to `include/` (SwiftPM layout).
2. `Package.swift`: `cxxLanguageStandard: .c++17` does not parse → `.cxx17`.
3. Mixed Swift+ObjC++ in one SwiftPM target is unsupported → split into
   `NativeStockfishCore` (ObjC++) + `NativeStockfish` (Swift facade, depends on Core).
4. `NS_ERROR_ENUM` domain must be a declared global constant → added
   `extern NSString *const SFUCIClientErrorDomain;`.
5. Missing `*` on `SFControllerOptions *options` property.
6. Duplicate synthesized ivar for `engineClient` → backing ivar + manual getter.
7. (Workflow) retired `macos-14` runner label cancelled jobs instantly → `macos-latest`.

## What this proves / does not prove

Proves: the delivered native integration (SFUCIClient + StockfishAIController + Swift
facade) and Stockfish 19 genuinely compile and link for ARM64 iOS with Xcode 26.6 /
iPhoneOS 26.5 SDK — the same SDK generation as the recovered Chess.com 4.10.44 binary.

Does not yet prove: a full Chess.com app build (the original Xcode project and app
implementation sources are not available from the IPA — see MISSING-IMPLEMENTATIONS.md),
nor runtime behavior on simulator/device (launch/gameplay/memory tests require an app
target; the module compiled here is generic-destination, i.e. compile+link verified,
not launched).

Next verification step (optional, needs an app/test target): `xcodebuild test` on an
iOS Simulator destination exercising SFUCIClient start → bestmove → stop/restart.
