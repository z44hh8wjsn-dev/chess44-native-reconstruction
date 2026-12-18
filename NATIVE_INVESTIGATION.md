# Native investigation — Chess.com iOS 4.10.44 recovered interfaces

All citations are to the reconstructed header
`native/Chess/Chess.h` in the recovered-source backup
(`chess44-recovered-source.zip`), machine-generated from the Mach-O metadata of the
main `Chess` binary (147,752,928 bytes). Line numbers refer to that file.
Where a fact could **not** be determined from recovered material, it is marked
**UNKNOWN** — those points are also the integration risks listed in §7.

---

## 1. What the IPA actually contains (inventory evidence)

Original IPA entry inventory (6,521 entries), counted from the IPA central
directory:

| Item | Count | Meaning |
|---|---|---|
| `.swift` source files | **0** | No Swift implementation source ships in an IPA |
| `.m` / `.mm` source files | **0** | No Obj-C implementation source ships |
| `.storyboard` / `.xib` sources | **0 / 0** | Only compiled nibs ship |
| `.nib` (compiled) | 829 | Compiled interface archives |
| `.storyboardc` (compiled) | 640 | Compiled storyboard bundles |
| `.xcassets` (source) | **0** | No asset-catalog sources |
| `.car` (compiled) | 22 | Compiled asset catalogs (excluded from text recovery) |
| `.xcodeproj` / workspace | **0** | No project file |
| `.framework` bundles | 35 | Compiled libraries only (React*, SDKs, design system…) |
| `.plist` (binary) | 180 | Converted to XML in recovery (incl. `Info.plist`) |
| Mach-O binaries | 40 | Main app + frameworks + extensions |

Recovery workspace (`scratch/reverse/`): 6,572 files; `.swift` = 0, `.m` = 0,
`.mm` = 0, reconstructed `.h` = 43 (one per Mach-O, generated), `.strings` = 3,734
(localization), `.nib` = 850. There are **no method bodies in the recovered
material** — only selectors, types, ivar layouts, and property metadata parsed from
Obj-C runtime structures and Swift reflection.

**Consequence (the central feasibility fact):** a compilable Chess.com application
cannot be rebuilt from this material. See `MISSING-IMPLEMENTATIONS.md`.

## 2. The actual game controller chain

```
CHGameViewController (:5831)                      <- UIViewController, owns the screen
  └─ _chessBoard : CHBoardView (:5831 block ivars) <- the visible board
       └_chessGame : CHGame (:5426)                <- the game model / rules engine
```

- `CHGameViewController` (`:5831`) conforms to `CHBoardViewDataSource`,
  `CHBoardViewDelegate`, `CHGameViewDelegate`, `CHMoveCollectionViewCellDelegate`,
  tab/button-bar data sources. Its ivars include `_chessBoard` (`CHBoardView`),
  `_landscapeView`/`_portraitView` (`CHGameView`, `:5755`), `_moveList`,
  `_audioPlayer` (`Chess.AudioPlayerBridge`).
- `CHBoardView` (`:4163`) is a `UIView` conforming to `CHGameDelegate`,
  `CHGameAnalysisDelegate`, `CHBoardViewAnimationDelegate`,
  `UIGestureRecognizerDelegate`, `CHEngineInteractionManagerDelegate`. It owns
  `_chessGame` (`CHGame`, `:4204`/`:4234`), `_audioPlayer`, `_hapticHandler`,
  piece image views, drag state (`_move`, `_preMoveDragMove`), and the flags
  `_allowUserToMakeWhiteMoves` / `_allowUserToMakeBlackMoves` (`:4168-4169`),
  `_myPieceColor` (`:4197`), `_computerState` (`:4190`), `_computerLevel` (`:4195`).
- `CHGame` (`:5426`) is the model: board buffer (`char *_boardPosition`, `:5427`),
  castling rights, EP square, player-to-move (`NSInteger _playerToMove`, `:5444`),
  `computerLevel` (`:5451`), `ceeDepth` (`:5456`), a `BinaryQuickAnalysisRunner`
  (`:5458`), move lists (`_prevMoves`/`_nextMoves`), and a positions dictionary.

**`CHGame` is the controller the AI must drive.** It is the only object that knows
legality, produces FEN, applies moves with animation, and already knows how to ask
Chess.com's own engine for a move (§3). The board view is a pure presentation +
input surface over it.

### Controller subclasses (mode classification)

| Class (Chess.h) | Superclass | Mode | AI-eligible? |
|---|---|---|---|
| `CHComputerAnalyzableGameViewController` (:2874) | `CHGameViewController` | Base for computer/analyzable games | — (base) |
| `CHPassPlayGameViewController` (:3694) | `CHComputerAnalyzable…` | Pass-and-play (2 humans, one device); has `_computerIsThinkingMove` (`:3694` block) and `CHComputerSetupViewControllerDelegate` | **Yes** — either/both seats can become AI |
| vs-computer configuration of `CHGameViewController` / `CHComputerAnalyzable…` with `CHComputerCustomSetupViewController` (:15349) | — | Play vs. computer (offline) | **Yes** |
| `CHAnalysisBoardViewController` (:3880) | `CHComputerAnalyzable…` | Analysis board | Yes (hint/best-move application through same path) |
| `CHLiveGameViewController` (:6159) | `CHComputerAnalyzable…` | **Online live** — conforms to `CHLiveChessClientDelegate` | **No — hard-excluded** |
| `CHDailyGameViewController` (:2890) | `CHComputerAnalyzable…` | **Online daily/correspondence** — `CHLiveChessClientDelegate` | **No — hard-excluded** |
| `CHLegacyRCNGameViewController` (:1338) | `CHComputerAnalyzable…` | Online clubs/tournaments (RCN) | **No — hard-excluded** |
| `CHSoloChessViewController` (:20232) | `UIViewController` + `WKNavigationDelegate` | Solo Chess — WKWebView running bundled JS (`JCE.js`/`SoloChessGame.js`) | Distinct JCE path; **not** the native pathway, not used |

The exclusion rule used by the delivered controller is structural, not heuristic:
any controller conforming to `CHLiveChessClientDelegate` is an online game whose
moves are server-synchronized. The AI controller requires its caller to supply an
explicit offline context and independently re-checks that the board's owning
controller class is not a live-client controller before searching (§6).

## 3. The existing move-submission pathway (human input)

Evidence from `CHBoardView` (`:4163-4657`):

1. `touchesBegan:withEvent:` / `touchesMoved:withEvent:` / `touchesEnded:withEvent:`
   / `touchesCancelled:withEvent:` (`:4406-4409`) — raw touch handling lives in the
   board view itself. Supporting state: `_touchesBegan`/`_touchesMoved`,
   `_firstSquareTapped`/`_secondSquareTapped`, `_moveMadeThroughTouches`,
   `_draggingImageView`, `squareForPoint:fileReceiver:rankReceiver:` (`:4340`),
   `highlightLegalMovesForSelectedPiece` (`:4344`).
2. Touch gating: `touchesDisabled` (`:4282`), `allowUserToMakeWhiteMoves` /
   `allowUserToMakeBlackMoves` (`:4287-4288`), `allowPremove` (`:4293`),
   `myPieceColor` (`:4296`). **This is the exact human-input switch an AI
   controller flips**: clear the allow-flag for the AI's color(s) and the original
   board stops accepting human moves for that side, with all animations/sounds
   intact because nothing about the board is replaced.
3. Move application from touches: `makeMove:throughTouches:` (`:4375`) on the view,
   delegating into the model (see §4). Promotion UI (`showPawnPromotionView:`,
   `createPromoteView:…`, `:4313-4378`) is board-owned; AI moves carry the
   promotion piece inline, so no promotion UI is needed for engine moves.
4. After the model accepts a move, the board animates it (`CHBoardViewAnimation`
   family, `:4209-4219`), plays sound (`playSoundForMove:` `:4454`,
   `AudioPlayerBridge`), and updates the move list/captured pieces
   (`updateMoveListAndCapturedPieces` `:4364`).

The AI controller therefore does **not** touch the board at all. It drives the same
model API the touches ultimately drive, and clears the board's allow-flags for AI
colors (glue responsibility, §6.3). Original interface, animations, sounds and
navigation are preserved by construction.

## 4. `CHGame` model API (the seam)

All methods below are on `CHGame` (`:5426-5634+`). Types are as recovered; `id`
returns are the reconstructed-header equivalent of "object, exact class not
recovered" — each is flagged where it matters.

| Need | Recovered selector | Line | Notes |
|---|---|---|---|
| Create with position | `initWithFEN:delegate:` | :5498 | `delegate` is `CHGameDelegate` (protocol empty in recovery — §5) |
| Chess960 create | `init960WithFEN:delegate:` | :5499 | 960 variant exists; AI controller treats 960 as unsupported until glue proves otherwise |
| FEN out | `fenForCurrentPosition:flipped:` | :5509 | Returns `id` — NSString FEN assumed, cast in glue |
| FEN out (full) | `fenForCurrentPosition:flipped:requirePlayerToMove:…:` | :5510 | Long form with component toggles |
| Load FEN | `loadFromFEN:` | :5531 | Replaces position |
| Legal moves (all) | `allLegalMoves` | :5514 | Returns `id` — element type UNKNOWN (LAN strings assumed, verified at runtime by controller) |
| Legal moves (one square) | `allLegalMovesFromFile:Rank:` | :5515 | `char` file/rank — basis UNKNOWN (§5) |
| Validate (chars) | `isValidMoveFromSourceRank:SourceFile:DestRank:DestFile:` | :5519 | All `char` |
| Validate (SAN) | `isValidSANMove:` | :5512 | — |
| Validate (generic) | `isValidMove:` | :5570 | Argument type UNKNOWN |
| Apply (chars, animated) | `makeMoveFromSourceRank:SourceFile:DestRank:DestFile:PromotingPiece:Animated:` | :5520 | Returns BOOL — the authoritative apply+validate in one call |
| Apply (chars, for-board) | `makeMoveFromSourceRank:…:ForBoard:Animated:` | :5548 | Internal variant with `char*` board buffer |
| Apply (encoded, animated) | `makeEncodedMove:Animated:` | :5521 | Encoded-move format UNKNOWN (Piotr-like; see `CHMoveSourceDestination` below) |
| Apply (object, animated) | `playSourceDestinationMove:validateMove:animated:nonFatalCode:` | :5537 | Takes `CHMoveSourceDestination`; `validateMove:YES` asks the model to validate |
| Apply (SAN) | `playSANMove:animated:` | :5535 | — |
| Whose move | `playerToMove` (property, `NSInteger`) | :5471/:5595 | Enum values UNKNOWN (§5) |
| Turn helpers | `whiteToMove` / `blackToMove` | :5528-5529 | BOOL helpers — usable without knowing enum values |
| Game over | `result` (`NSInteger`) | :5527 | Values UNKNOWN; glue supplies an `isGameOver` answer |
| Has moves | `hasLegalMoves` | :5513 | — |
| In check | `isChecked` | :5526 | — |
| Last move | `lastMove` | :5576 | — |

`CHMoveSourceDestination` (`:10456`) is the object form of a move: `char`
`sourceRank/sourceFile/destRank/destFile/promotedPiece/piece`, initializers
`initSR:SF:DR:DF:PP:` (`:10476`) and `initSR:SF:DR:DF:` (`:10477`),
`lanMove` (`:10486`, returns `id` — NSString LAN assumed), and class methods
`decodePiotrFirstCharacter:SourceRank:SourceFile:` /
`decodePiotrSecondCharacter:…` (`:10505-10506`) proving an internal Piotr-style
encoded-move string exists. `CHBoardSquare` (`:5414`) similarly carries `char`
`file`/`rank` with `initWithFile:Rank:` (`:5419`).

**The char basis (0-based vs 1-based rank, `'a'-'h'` vs 0-7 file) is UNKNOWN from
headers.** The delivered controller does not guess: it validates the UCI move
against `allLegalMoves` first (string comparison, basis-free), and only uses the
char API inside a runtime self-check that tries the candidate bases against
`isValidMoveFromSourceRank:…` and fails closed (no move) if none validates (§6.2).

## 5. What is missing in the recovered interfaces (unknowns)

1. **Empty delegate protocols.** `CHEngineInteractionManagerDelegate` (`:93203`),
   `CHGameDelegate` (`:93231`), and `CHBoardViewDelegate` (`:93249`) are recovered
   as *empty* protocols. Their real methods (move-made callbacks, engine callbacks)
   are implemented by Swift/Obj-C code whose protocol declarations did not survive
   reconstruction (likely declared in Swift or in headers not embedded in the
   binary). `CHBoardViewDataSource` (`:93252`) recovered only 4 methods. **Impact:**
   the AI controller cannot subscribe to "move made" delegate callbacks from the
   headers alone; the glue in the original project must wire notifications using
   the project's real headers. The controller is therefore *notification-driven by
   the glue* (`notifyPositionChanged`), not self-subscribing.
2. **`playerToMove` / `myPieceColor` enum values UNKNOWN.** Both are `NSInteger`
   (`q`). White/black raw values are not in recovered material. The controller
   avoids the enum entirely where possible (`whiteToMove`/`blackToMove`) and takes
   an explicit color-mapping from glue for the general case.
3. **Rank/file/promotion char encodings UNKNOWN** (see §4). Mitigated by runtime
   validation, but the *primary* apply path choice (object vs encoded) has a real
   evidence ranking: `playSourceDestinationMove:validateMove:animated:nonFatalCode:`
   with a `CHMoveSourceDestination` built by `initSR:SF:DR:DF:PP:` is preferred
   because every type in that chain is recovered; `makeEncodedMove:Animated:` is
   **not** used because the encoded format's construction is not recoverable.
4. **`allLegalMoves` element type UNKNOWN.** If elements are not LAN strings, the
   controller's string-membership validation silently degrades to the char-API
   path (both bases tried). Fail-closed in all cases.
5. **Swift `EngineController` module API is opaque.** `EngineController.ChessEngineController`
   (`:50646`) recovers as a bare `Swift._SwiftObject` with no methods/ivars;
   `ChessGameController` (`:50653`) exposes ivars only (`initialFen`, `is960`,
   `currentNode`, `engineController`, `taskManager`, `tree`…). Swift reflection in
   the binary contains more, but no usable public API can be reconstructed
   responsibly. The integration therefore does **not** call into `EngineController`
   directly; it treats `CHEngineInteractionManager` (fully recovered Obj-C surface,
   §6) as the existing seam and `CHGame` as the stable model API.

## 6. The existing native engine seam — Chess.com already has one

This is the most important finding: **the app already contains a native engine
adapter**, and the AI controller is designed to sit beside/replace it at exactly
one well-defined point.

### 6.1 `CHEngineInteractionManager` (`:4981-5084`)

Singleton (`+sharedInstance`, `:5083`), threaded (`startThreadWithSelector:lock:`
`:5011`, `shouldStopEngineThread`, command queue with three locks `:4991-4994`):

- Lifecycle: `startEngine:` (`:5012`), `startEngineOutput:` (`:5013`), `stopEngine` (`:5019`), `stopCurrentCommand` (`:5018`)
- Raw channel: `commandToEngine:` (`:5015`), `sendCommand:` (`:5016`), `commitCommands` (`:5017`), `getCommand` (`:5014`)
- CEE command builders: `ceeNewGame` (`:5021`), `ceePosition:moves:is960:depth:` (`:5022`),
  `ceeGoWithMultiPV:is960:time:depth:analysingFEN:ignoreBestMove:withDelegate:` (`:5030`),
  `ceeValidateFEN:withDelegate:` (`:5026`), `ceeSetUserPieceColor:` (`:5027`),
  `ceeSetWhiteElo:blackElo:` (`:5028`), `ceeFetchThreatsWithDelegate:` (`:5029`), `ceePush:`/`ceePop:` (`:5024-5025`)
- High-level entry points: `analyzePosition:is960:withDelegate:multiPV:depth:searchTime:ignoreBestMove:` (`:5034`),
  **`thinkMoveWithInitialFEN:is960:level:thinkTime:withDelegate:` (`:5035`)** — the
  "computer opponent move" entry point
- Delegate delivery (on `CHEngineInteractionManagerDelegate`): `receivedBestMove:ponderMove:` (`:5039`),
  `bestMove:` (`:5048`), `receivedSearchInfo:` (`:5038`), `searchInfo:` (`:5049`),
  `fenValidated:` (`:5052`) — note `ignoreBestMove` (`:5004`) already implements
  stale-bestmove draining, the same semantics the delivered UCI client uses.

### 6.2 Wrappers that already call it

- `CHGame.makeEngineMove` (`:5583`) and `CHGame.findHint` (`:5582`);
  `CHBoardView.makeEngineMove` (`:4480`). These are how the original app produces
  computer-opponent moves today.
- `CHGame` engine-sync hooks: `syncCEEWithDepth:` (`:5500`), `syncCEEWithDepth:inputs:` (`:5501`),
  `resyncWithCEE` (`:5502`), `synchronizeWithCEE` property (`:5490`), `ceeDepth` (`:5456`).
- `Chess.EngineStarter` (`:38602`): `+shared`, `initializeEngine`, `stopEngine`,
  `+currentEngineVersion` — the documented start/stop lifecycle for the embedded engine.
- `Chess.BinaryQuickAnalysisRunner` (`:38546`): `runWithInitialFen:is960:moves:playerColor:…completion:` —
  game-review/quick-analysis driver, holding a `gameController` (`EngineController.ChessGameController`).

### 6.3 Where Stockfish attaches — and where it must not

Two attachment strategies exist. The delivered code implements **both behind the
same controller**, selectable in glue:

- **Strategy A (recommended, least invasive): drive `CHGame` directly.**
  The controller never touches `CHEngineInteractionManager`. It reads FEN from
  `CHGame`, asks its own embedded Stockfish (`SFUCIClient`) for a move, validates
  against `CHGame`, and applies via `playSourceDestinationMove:…animated:YES`.
  The board's allow-flags are cleared for AI colors by glue. Chess.com's own
  engine thread is untouched; analysis/coach features keep working. This is the
  strategy the delivered `StockfishAIController` implements.
- **Strategy B (replace the brain inside the existing adapter):** reimplement
  `CHEngineInteractionManager`'s internals so `thinkMoveWithInitialFEN:…` answers
  from Stockfish instead of CEE. This preserves every existing caller
  (`makeEngineMove`, quick analysis, bots) with zero call-site changes — but it
  requires the missing `CHEngineInteractionManager` implementation (§7) and risks
  breaking coach/analysis features that share the CEE channel
  (`receivedBotChatMessage:audioUrlHash:retryMistakes:` `:5041`). Documented here
  for completeness; **not** implemented, because its prerequisite source is missing
  and Strategy A reaches the same user-visible behavior through public model APIs.

Binary strings corroborate the embedded-engine picture: `CEE_UCI`, `STOCKFISH_18_NNUE`,
`STOCKFISH_16_1_NNUE` (and older) version tags, an embedded
`explanation-engine/src/engine_uci.cpp` translation unit, `embedded_maia_net`, and
`uci-search-v1`. The engine and its NNUE nets are statically linked into the main
`Chess` Mach-O — there are no separate engine/net files in the bundle (verified:
no `*.nnue`/engine data files in the IPA inventory). That embedded engine is
**not** extractable as a linkable library from the IPA, which is why this package
builds Stockfish 19 from official source (`build-stockfish-ios.sh`) instead of
trying to reuse Chess.com's binary.

## 7. Interface-sufficiency matrix

| Integration need | Recovered? | Evidence / gap |
|---|---|---|
| Get FEN from model | ✅ Yes | `fenForCurrentPosition:flipped:` :5509 |
| Whose turn / game over | ⚠️ Partial | `whiteToMove`/`blackToMove` :5528-29, `hasLegalMoves` :5513; `playerToMove`/`result` enum values unknown |
| Legal-move validation | ✅ Yes (runtime-checked) | `allLegalMoves` :5514, `isValidMoveFromSourceRank:…` :5519; element types/bases unknown → runtime self-check |
| Apply move with original animation/sound | ✅ Yes | `playSourceDestinationMove:validateMove:animated:nonFatalCode:` :5537; `makeMoveFromSourceRank:…Animated:` :5520 |
| Suppress human input for AI side | ✅ Yes | `allowUserToMakeWhiteMoves/BlackMoves` :4287-88 (board view) |
| Know when position changed | ❌ No (from headers) | `CHGameDelegate`/`CHBoardViewDelegate` empty :93231/:93249 → glue must notify |
| Reuse existing engine adapter API | ✅ Yes (surface), ❌ No (bodies) | `CHEngineInteractionManager` :4981 fully declared; implementation missing |
| Call Swift `EngineController` API | ❌ No | Ivars only :50646-50720 |
| Build the app | ❌ No | No sources/project/assets/signing (§1, MISSING-IMPLEMENTATIONS.md) |
| Link Chess.com's embedded engine | ❌ No | Statically linked in Mach-O, not a separable library |

**Verdict:** the recovered interfaces are sufficient to *design and write* the
native AI controller correctly against the real model API, with all unknowns
either avoided or runtime-verified fail-closed. They are not sufficient to
*compile* a Chess.com application, because the application's own implementation
files are absent from the IPA. Both halves of that sentence matter and both are
evidenced above.

## 8. Offline-only enforcement

- Eligible contexts are enumerated, not inferred: vs-computer (offline),
  pass-and-play, analysis board. The controller's `SFGameContext` must be set by
  glue from the actual owning view-controller type; `OnlineLiveOrDaily` (and any
  unknown) makes every search request fail before the engine is touched.
- Independent second check in glue (documented in the glue template): if the
  owning controller conforms to `CHLiveChessClientDelegate`, the controller is
  never attached. The known online controllers are listed in §2.
- No network code exists in the native package at all. Stockfish runs in-process;
  the only file it reads is its bundled NNUE net.

## 9. Stockfish (native) — summary

Full details in `NativeStockfish/STOCKFISH-NATIVE.md`. Key points:

- Official Stockfish **19** (`sf_19`, latest release 2026-09-05): source zip
  373,314 bytes contains sources only — NNUE nets are fetched by `make net`.
- Entry points (verified in fetched source): `main()` (`src/main.cpp:39-52`) →
  `Attacks::init()`, `Position::init()`, `UCIEngine(CommandLine)`, `Tune::init(...)`,
  `UCIEngine::loop()` (`src/uci.h:44`); loop reads `std::cin` (`src/uci.cpp:104`),
  exits only on `quit` (`src/uci.cpp:188`); `stop` halts search without quitting
  (`src/uci.cpp:113-114`) — the exact semantics `SFUCIClient` relies on.
- iOS build: the official Makefile has no iOS target (`apple-silicon` = macOS ARM64,
  `src/Makefile:397-404`, and its Darwin branch injects `-mmacosx-version-min`
  `:598-606`). `build-stockfish-ios.sh` therefore compiles the Makefile's own
  `SRCS` list (`:79-84`) directly with clang++ for `arm64-apple-ios17.0`, reusing
  the apple-silicon flag set (`-DUSE_POPCNT`, `-DUSE_NEON=8`,
  `-march=armv8.2-a+dotprod -DUSE_NEON_DOTPROD`, `-O3 -funroll-loops`,
  `-fno-exceptions -std=c++17`) and archives `libstockfish.a`.
- Embedding: iOS apps cannot spawn a helper executable, so `SFUCIClient` runs
  Stockfish's UCI loop **in-process on a dedicated thread**, with stdin/stdout
  redirected to pipes for the loop's lifetime (save/restore of fds 0/1 documented
  in the code). This is the standard embedding pattern for Stockfish on iOS.
