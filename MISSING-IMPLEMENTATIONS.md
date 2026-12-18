# Missing native implementations — exactly what a compilable app requires

The recovered material is a decrypted IPA plus everything mechanically derivable
from its binaries. The following items are **absent** from that material. Each row
states the evidence (counts from the original IPA's 6,521-entry inventory and the
6,572-file recovery workspace) and what it blocks. Nothing here was invented to
fill the gaps, per the task instruction.

## A. Application implementation source (the core blocker)

| # | Missing item | Evidence | Blocks |
|---|---|---|---|
| A1 | All Swift implementation files (`.swift`) for the app target | 0 `.swift` in IPA and in recovery. Swift code exists only as compiled Mach-O + reflection metadata in the 147 MB main binary. | Compiling the app at all; `EngineController` module API (§5.5 of investigation) |
| A2 | All Objective-C/C++ implementation files (`.m`, `.mm`, `.cpp`) | 0 in IPA and recovery. Includes `CHGame`, `CHBoardView`, `CHEngineInteractionManager`, view controllers — all 7,808 classes / 73,471 methods exist only as declared interfaces in reconstructed headers. | Compiling the app; Strategy B engine replacement; delegate protocol contents |
| A3 | Original C/C++ engine sources (CEE / explanation-engine / Maia / embedded Stockfish-family) | Present only as compiled code + strings (`engine_uci.cpp` path, `STOCKFISH_18_NNUE`, `embedded_maia_net`). No sources, no linkable library, no separable `.a`/`.xcframework`. | Reusing Chess.com's embedded engine; must build Stockfish 19 separately (script provided) |
| A4 | Bodies of the three empty recovered protocols | `CHEngineInteractionManagerDelegate`, `CHGameDelegate`, `CHBoardViewDelegate` reconstruct empty (Chess.h:93203/93231/93249). Real methods live in missing A1/A2 sources. | Self-subscribing AI controller; glue must wire notifications from real headers |

## B. Project and build configuration

| # | Missing item | Evidence | Blocks |
|---|---|---|---|
| B1 | Xcode project / workspace (`.xcodeproj`, `.xcworkspace`) | 0 in IPA | Any build; target definitions, build phases, schemes |
| B2 | Dependency manifests for app code (`Package.swift`, `Podfile`, Cartfile) | 0 in IPA/recovery (35 compiled `.framework` bundles ship with no manifests) | Reproducing the dependency graph (RxSwift, React Native, SDKs…) |
| B3 | Build settings (deployment target is inferable — iOS 17+ — but per-target settings, flags, Swift version are not) | Only `Info.plist` (converted) survives | Faithful rebuild configuration |

## C. Interface / asset sources

| # | Missing item | Evidence | Blocks |
|---|---|---|---|
| C1 | Storyboards / XIBs in source form | 0 `.storyboard`, 0 `.xib`; 640 `.storyboardc` + 829 `.nib` compiled archives only | Editing/rebuilding UI screens |
| C2 | Asset catalogs (`.xcassets`) incl. app icon, theme catalogs | 0 `.xcassets`; 22 compiled `.car` only (also excluded from text recovery) | Rebuilding icons/images; `actool` inputs do not exist |
| C3 | Source fonts/images that ship only inside `.car`/frameworks | Partially recoverable as loose PNGs (107) etc., but catalog membership/order is lost | Pixel-faithful asset rebuild |

## D. Signing and distribution

| # | Missing item | Evidence | Blocks |
|---|---|---|---|
| D1 | Code-signing identity, provisioning profiles, entitlements source | 0 provisioning/entitlement files in IPA/recovery (the shipped binary's signature is Apple-issued to the original team and is not transferable) | Installing a rebuilt app on a device under your own identity (a *new* identity can be created in Xcode — but that produces a differently-signed fork, not the original app) |

## E. Third-party source (frameworks are binaries only)

| # | Missing item | Evidence | Blocks |
|---|---|---|---|
| E1 | Sources for all 35 bundled frameworks (React Native modules, FB/InMobi/Vungle/Intercom SDKs, Lottie, Rive, RxSwift…) | `.framework` bundles contain Mach-O + headers-plists only | Rebuilding from source; binary frameworks *can* be linked as-is in a hypothetical project, but their module maps/versions must be matched by hand |

## F. What the recovered material DOES contain (for balance)

- Reconstructed Obj-C/Swift *interfaces* for 40 Mach-O binaries: 7,808 classes,
  1,976 protocols, 73,471 methods (signatures + ivar layouts) — sufficient to
  write the delivered controller against the real `CHGame` API.
- Mach-O inventories, ASCII/UTF-16 strings, Swift symbol lists, URLs/API paths.
- 180 binary plists converted to XML (including `Chess.app/Info.plist`).
- Decompiled Hermes JS (237 bundles) and plain JS (`JCE.js`, `SoloChessGame.js`).
- Decoded Polyglot bot opening books, protobuf definitions, localizations
  (3,734 `.strings`), sounds, fonts, Rive files, and loose image assets.
- Compiled nibs/storyboardc and `.car` catalogs (present in the IPA; excluded
  from the text recovery zip, recoverable from the IPA itself).

## Bottom line

A compilable *original* Chess.com 4.10.44 application cannot be produced from an
IPA — by anyone, with any tooling — because an IPA fundamentally does not contain
the items in §A–§D. This is a property of the artifact, not a gap in effort. The
deliverable therefore consists of (1) this exact missing-items accounting,
(2) a complete evidence-based native integration design, and (3) real native
Stockfish adapter/controller code + ARM64 build script that compile into the
original project the moment that project is available from its/rightful source.
Presenting anything stronger (a "rebuilt compilable Chess.com with Stockfish")
would require inventing the missing implementations, which the task forbids.
