# Build-environment audit — why Phase 5 (Mac/Xcode build) cannot run here

Date: 2026-12-18. Environment: the browser-based agent sandbox in which this
package was assembled (a JavaScript worker with a virtual filesystem, plus a
live web-preview page). There is **no Mac, no Xcode, no `xcodebuild`, no iOS
SDK/simulator, and no shell** in this environment. Phase 5 of the task
("Use an actual Mac with Xcode and the iOS SDK") is therefore not executable
here, and no build was run or claimed.

## What was actually attempted (evidence, not assertion)

The Browser Devkit (`browser-devkit-quickstart`) advertises a browser-hosted
LLVM Clang suite (`llvm-cargo-preloaded`: clang/clang++/lld/llvm-ar) runnable
via `devkit.run(...)` inside the worker. Attempts made this session:

| Attempt | Command | Result |
|---|---|---|
| Import devkit module | `import('https://user.uploads.dev/file/3f2118861273dab303711a42eb9cfa8f.js')` | ✅ OK |
| Discover clang tools | `devkit.discover('llvm clang compiler')` | ✅ OK — 29 results, incl. `llvm-cargo-preloaded` |
| Read clang help | `devkit.help('clang')` | ✅ OK (returned the pack description) |
| Clang version | `devkit.run('clang', ['--version'], {cwd:'scratch/devkit-test', pack:'llvm-cargo-preloaded'})` | ❌ `Error: The object can not be found here.` |
| iOS-target syntax check | `devkit.run('clang++', ['-target','arm64-apple-ios17.0','-fsyntax-only','ios_syntax_test.mm'], …)` | ❌ same error |
| Control: Lua hello-world | `devkit.run('lua', ['main.lua'], {cwd:'scratch/project'})` | ❌ same error |
| Control retry | clang `--version` from a different cwd | ❌ same error |

`devkit.run()` fails for *every* command in this sandbox, including a Lua
`print(6*7)` — i.e. no native compiler can be executed here at all, let alone
an Apple toolchain. (Raw attempt logs were saved during the session as
`scratch/devkit_attempt*.json`; results quoted verbatim above.)

## Why even a working browser Clang would not suffice

Compiling `SFUCIClient.mm`/`StockfishAIController.mm` for iOS requires Apple's
proprietary SDK: `Foundation.framework`/`UIKit` headers and modules, the
`iphoneos`/`iphonesimulator` sysroots, `codesign`, `simctl`, and Xcode's
build system (`xcodebuild`). None of these exist or can be obtained inside a
browser worker; an LLVM binary targeting `arm64-apple-ios17.0` without the
SDK fails at `#import <Foundation/Foundation.h>` immediately. Launching and
instrumenting a UI app (Phase 5 items 4–9) additionally requires a macOS host
running Simulator or a physical device — categorically outside a browser.

## What this environment *can* do (and was used for)

- Deterministic file/byte work: ZIP inventory, Mach-O/header parsing results
  from the recovery, SHA-256 verification (sanity-vector-checked pure-JS
  implementation), ZIP writing and re-inflation verification.
- JS/WASM execution — used in the earlier, superseded web prototype to verify
  Stockfish 19 WASM through a UCI adapter (43/43 behavioral tests). That
  validates the *protocol logic* the native client mirrors; it is **not**
  evidence of a native build and is not presented as such.

## Bottom line for Phase 5

Native ARM64 compilation, linking, bundling, launch, gameplay, AI-vs-AI,
promotion/castling, restart and memory tests (task Phase 5, items 1–9) all
remain **NOT RUN**. They require the Mac checklist in `TESTING-REPORT.md` §3.
Any build log attached to a future delivery from a real Mac run should be
kept verbatim (including failures) — this package contains none, honestly.
