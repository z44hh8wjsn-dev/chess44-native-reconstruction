# Universal Mod Menu (UMMenuTweak.dylib)

A GameGuardian / iOSGod-style **memory value editor** that floats over any
game/app you inject it into: search process memory for a value you can see
(coins, ammo, gems, health…), refine the results in-game, then **edit or
freeze** the survivors to any amount you like.

## How to use (the classic loop)

1. Open your game and note the exact value (e.g. coins = `0`).
2. Tap the red **MOD** button, type the value, pick the type
   (`I32` covers most coin/ammo counters; `F32` for floats like speed or
   health bars; `I64` for big values), tap **Search**.
3. Back in the game, spend/earn some coins, return, and tap **More**
   (value went up), **Less** (went down), **Changed**, or **Same**
   (nothing changed in between). Repeat until only a few results remain —
   the row list shows address = current value for each candidate.
4. Type your desired amount and tap **Set All** (or set a single row),
   or flip **Freeze value** to keep rewriting the amount every 120 ms so
   the game can't snap it back. **Restore** writes the original values
   back.

## Install

Same as the Chess44 tweak:

- **LiveContainer:** Tweaks tab → Import `UniversalModMenu.dylib` into an
  app folder → Sign → set that game's **Tweak Folder** to it → launch the
  game fullscreen and tap **MOD**. Delete older copies first so only one
  menu loads.
- **Direct injection:** add `@executable_path/Frameworks/UniversalModMenu.dylib`
  to your own IPA copy (see `Tweak/inject.sh` pattern), sign with your
  personal cert, install.

## Limitations (read this before raging at a 0-result search)

- Values must be stored as plain numbers in the game's memory (I8/I16/I32/
  I64/F32/F64, exact match). Encrypted, XOR-obfuscated, string-formatted,
  or server-tracked values (online games, most live-service currencies)
  **will not work** — editing local memory can't change what a server
  believes, and online cheating can get accounts banned. Use it on
  offline / single-player games.
- Searching `0` returns *a lot* of hits by nature. Always refine
  (More/Less after changing the value in-game) before editing, and prefer
  editing a handful of refined results over thousands of raw hits.
- Editing the wrong address can crash the game. **Restore** undoes your
  edits; when in doubt, restore first.
- No speed-hack / pointer-scan / disassembly features — this is the value
  editor/freeze core (the 90% use case), not a full GameGuardian clone.
  Speed hacks on iOS require hooking time functions per-game and are
  unreliable; deliberately excluded.

## Build

`Build Universal Mod Menu dylib` GitHub Actions workflow (macos-latest):
clang++ arm64, iOS 17.0, ad-hoc signed, uploaded as the
`UniversalModMenu-dylib` artifact. Source is the single file
`UMMenuTweak.mm` (original code, no third-party assets).
